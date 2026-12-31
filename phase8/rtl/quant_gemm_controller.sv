// Phase 8: wraps phase6/rtl/gemm_controller.sv (unchanged) with a bias-add
// / ReLU / requantize stage on the output read path, turning a raw tiled
// GEMM into a quantized linear layer: Y = requantize(ReLU(X*W + b)).
//
// Composition, not modification: like gemm_controller.sv wrapping
// feed_controller.sv, and gemm_accelerator.sv wrapping gemm_controller.sv,
// this module instantiates gemm_controller.sv exactly as Phase 6 left it --
// already verified in simulation and running on real hardware (Phase 7) --
// and adds new logic entirely on top, rather than editing it.
//
// Where bias_relu.sv attaches: gemm_controller's own out_re/out_raddr/
// out_rdata already give a clean "host reads one finished element at a
// time" interface (1-cycle registered read, via its internal
// feed_controller -> output_buffer). This module sits between that
// interface and the real host: it forwards out_re/out_raddr straight
// through to gemm_controller AND to a new bias buffer in the same cycle,
// then feeds gemm_controller's raw psum output and the matching bias value
// into bias_relu.sv the cycle after. That adds one more cycle of
// registered latency on top of gemm_controller's own -- this module's
// out_rdata is valid *two* cycles after out_re/out_raddr are asserted, not
// one. (Same principle as the Avalon-MM "uniform read latency" lesson from
// Phase 7 -- see docs/hps_integration_guide.md section 2.1 -- just one
// cycle deeper here.)
//
// Bias addressing: bias is per output *column* (standard Y=XW+b
// broadcasts one bias value across every row of a column), not per tile,
// so the bias buffer is N_TILES*N deep -- one entry per full-width output
// column -- and is loaded once up front, not reloaded per tile the way
// A/B are. gemm_controller's out_raddr is row-major within a tile
// (idx = i*N + j, see phase7/rtl/gemm_accelerator.sv's header), so the
// local column j is out_raddr's low $clog2(N) bits; the full column is
// n_tile*N + j.
module quant_gemm_controller #(
    parameter int N            = 4,
    parameter int DATA_WIDTH   = 8,    // INT8 operands and quantized output
    parameter int ACC_WIDTH    = 32,   // INT32 accumulator and bias width
    parameter int M_TILES      = 2,
    parameter int N_TILES      = 2,
    parameter int K_TILES      = 2,
    parameter int SHIFT_AMOUNT = 8     // bias_relu's requantization shift -- see phase8/rtl/bias_relu.sv
) (
    input logic clk,
    input logic rst_n,

    input  logic start,
    output logic done,

    // Tile-load handshake -- unchanged passthrough, see gemm_controller.sv's header.
    output logic                       load_req,
    output logic [$clog2(M_TILES)-1:0] m_tile,
    output logic [$clog2(N_TILES)-1:0] n_tile,
    output logic [$clog2(K_TILES)-1:0] k_tile,
    input  logic                       load_done,

    input logic                         a_we    [N],
    input logic [$clog2(N)-1:0]         a_waddr [N],
    input logic signed [DATA_WIDTH-1:0] a_wdata [N],
    input logic                         b_we    [N],
    input logic [$clog2(N)-1:0]         b_waddr [N],
    input logic signed [DATA_WIDTH-1:0] b_wdata [N],

    // Bias load port -- one entry per full output column, loaded once
    // before the first `start` (bias doesn't vary per tile or per pass).
    input logic                                   bias_we,
    input logic [$clog2(N_TILES*N)-1:0]           bias_waddr,
    input logic signed [ACC_WIDTH-1:0]            bias_wdata,

    // Output-tile-ready handshake -- unchanged passthrough. out_rdata is
    // now the quantized INT8 activation, not the raw INT32 psum, and takes
    // two cycles after out_re/out_raddr to become valid (see module header).
    output logic                         tile_done,
    input  logic                         tile_ack,
    input  logic                         out_re,
    input  logic [$clog2(N*N)-1:0]       out_raddr,
    output logic signed [DATA_WIDTH-1:0] out_rdata
);

    localparam int BIAS_AW = $clog2(N_TILES * N);
    localparam int COL_W   = $clog2(N);

    // --- gemm_controller, unchanged ---
    logic signed [ACC_WIDTH-1:0] raw_psum;

    gemm_controller #(
        .N          (N),
        .DATA_WIDTH (DATA_WIDTH),
        .ACC_WIDTH  (ACC_WIDTH),
        .M_TILES    (M_TILES),
        .N_TILES    (N_TILES),
        .K_TILES    (K_TILES)
    ) gc (
        .clk        (clk),
        .rst_n      (rst_n),
        .start      (start),
        .done       (done),
        .load_req   (load_req),
        .m_tile     (m_tile),
        .n_tile     (n_tile),
        .k_tile     (k_tile),
        .load_done  (load_done),
        .a_we       (a_we),
        .a_waddr    (a_waddr),
        .a_wdata    (a_wdata),
        .b_we       (b_we),
        .b_waddr    (b_waddr),
        .b_wdata    (b_wdata),
        .tile_done  (tile_done),
        .tile_ack   (tile_ack),
        .out_re     (out_re),
        .out_raddr  (out_raddr),
        .out_rdata  (raw_psum)
    );

    // --- Bias buffer -- reuses activation_buffer.sv's simple dual-port
    // BRAM pattern unchanged (host writes, hardware reads), just sized for
    // ACC_WIDTH-wide bias values instead of DATA_WIDTH-wide operands. ---
    logic [BIAS_AW-1:0] bias_raddr;
    logic signed [ACC_WIDTH-1:0] bias_rdata;

    assign bias_raddr = BIAS_AW'(n_tile) * BIAS_AW'(N) + BIAS_AW'(out_raddr[COL_W-1:0]);

    activation_buffer #(
        .DATA_WIDTH (ACC_WIDTH),
        .DEPTH      (N_TILES * N),
        .ADDR_WIDTH (BIAS_AW)
    ) bias_buf (
        .clk   (clk),
        .we    (bias_we),
        .waddr (bias_waddr),
        .wdata (bias_wdata),
        .re    (out_re),
        .raddr (bias_raddr),
        .rdata (bias_rdata)
    );

    // --- bias add / ReLU / requantize, one cycle behind gemm_controller's
    // own registered read (see module header for the full timing story). ---
    logic out_re_d;
    always_ff @(posedge clk or negedge rst_n)
        if (!rst_n) out_re_d <= 1'b0;
        else        out_re_d <= out_re;

    bias_relu #(
        .DATA_WIDTH   (DATA_WIDTH),
        .ACC_WIDTH    (ACC_WIDTH),
        .SHIFT_AMOUNT (SHIFT_AMOUNT)
    ) br (
        .clk       (clk),
        .rst_n     (rst_n),
        .valid_in  (out_re_d),
        .acc_in    (raw_psum),
        .bias_in   (bias_rdata),
        .valid_out (),           // unused here -- out_rdata's timing is fixed/known, see module header
        .data_out  (out_rdata)
    );

endmodule
