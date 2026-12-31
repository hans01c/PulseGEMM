// Phase 8 Avalon-MM slave wrapper around phase8/rtl/quant_gemm_controller.sv --
// same shape as phase7/rtl/gemm_accelerator.sv (which wraps the un-quantized
// gemm_controller.sv), extended with a BIAS_DATA write window and a second
// read-latency register stage. See that file's header for the register-map
// and host-sequence conventions this one reuses unchanged.
//
// Register map (word address, all registers 32-bit):
//   0                  CONTROL   write: bit0=start, bit1=load_done, bit2=tile_ack
//   1                  STATUS    read:  bit0=done,  bit1=load_req,  bit2=tile_done
//   2                  TILE_INFO read:  {m_tile, n_tile, k_tile} packed low-to-high
//   4  .. 4+NN-1              A_DATA[0..NN-1]    write: A[m_tile][k_tile] row-slice, idx = row*N + k
//   4+NN .. 4+2NN-1           B_DATA[0..NN-1]    write: B[k_tile][n_tile] col-slice, idx = col*N + k
//   4+2NN .. 4+3NN-1          OUT_DATA[0..NN-1]  read:  finished tile's quantized Y[i][j], idx = i*N + j
//   4+3NN .. 4+3NN+N_FULL-1   BIAS_DATA[0..N_FULL-1]  write: bias[j], one entry per FULL output column
//                                                      (not per tile -- load once, before the first start)
// (NN = N*N, 16 for the default N=4; N_FULL = N_TILES*N, 8 for the default tiling.)
//
// Host sequence: load BIAS_DATA once (N_FULL words) -> same per-tile
// load_req/tile_done loop as gemm_accelerator.sv, except OUT_DATA now holds
// the quantized INT8 result (still read as a 32-bit sign-extended word),
// and needs two extra cycles of latency after issuing a read, not one.
//
// Read latency: uniform 2-cycle read latency on every address now, not 1
// (see quant_gemm_controller.sv's header for why: its own OUT_DATA read
// path is naturally 2 cycles -- gemm_controller's registered read, plus
// bias_relu's own pipeline register -- so CONTROL/STATUS/TILE_INFO need
// *two* explicit register stages here to match, not one). When wiring this
// into Platform Designer, set this Avalon-MM slave's "Read Latency" to 2.
module quant_gemm_accelerator #(
    parameter int N            = 4,
    parameter int DATA_WIDTH   = 8,
    parameter int ACC_WIDTH    = 32,
    parameter int M_TILES      = 2,
    parameter int N_TILES      = 2,
    parameter int K_TILES      = 2,
    parameter int SHIFT_AMOUNT = 8,
    parameter int AVS_WIDTH    = 8   // avs_address width (word address)
) (
    input logic clk,
    input logic rst_n,

    input  logic                    avs_write,
    input  logic                    avs_read,
    input  logic [AVS_WIDTH-1:0]    avs_address,
    input  logic [31:0]             avs_writedata,
    output logic [31:0]             avs_readdata
);

    localparam int NN         = N * N;
    localparam int N_FULL     = N_TILES * N;
    localparam int ADDR_W_ROW = $clog2(N);
    localparam int BIAS_AW    = $clog2(N_FULL);
    localparam int MT_WIDTH   = $clog2(M_TILES);
    localparam int NT_WIDTH   = $clog2(N_TILES);
    localparam int KT_WIDTH   = $clog2(K_TILES);

    localparam int A_BASE    = 4;
    localparam int B_BASE    = A_BASE + NN;
    localparam int OUT_BASE  = B_BASE + NN;
    localparam int BIAS_BASE = OUT_BASE + NN;

    // --- quant_gemm_controller instance and its passthrough ports ---
    logic start, done;
    logic                    load_req;
    logic [MT_WIDTH-1:0]     m_tile;
    logic [NT_WIDTH-1:0]     n_tile;
    logic [KT_WIDTH-1:0]     k_tile;
    logic                    load_done;

    logic                         a_we    [N];
    logic [ADDR_W_ROW-1:0]        a_waddr [N];
    logic signed [DATA_WIDTH-1:0] a_wdata [N];
    logic                         b_we    [N];
    logic [ADDR_W_ROW-1:0]        b_waddr [N];
    logic signed [DATA_WIDTH-1:0] b_wdata [N];

    logic                          bias_we;
    logic [BIAS_AW-1:0]            bias_waddr;
    logic signed [ACC_WIDTH-1:0]   bias_wdata;

    logic tile_done, tile_ack;
    logic                          out_re;
    logic [$clog2(NN)-1:0]         out_raddr;
    logic signed [DATA_WIDTH-1:0]  out_rdata;

    quant_gemm_controller #(
        .N            (N),
        .DATA_WIDTH   (DATA_WIDTH),
        .ACC_WIDTH    (ACC_WIDTH),
        .M_TILES      (M_TILES),
        .N_TILES      (N_TILES),
        .K_TILES      (K_TILES),
        .SHIFT_AMOUNT (SHIFT_AMOUNT)
    ) ctrl (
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
        .bias_we    (bias_we),
        .bias_waddr (bias_waddr),
        .bias_wdata (bias_wdata),
        .tile_done  (tile_done),
        .tile_ack   (tile_ack),
        .out_re     (out_re),
        .out_raddr  (out_raddr),
        .out_rdata  (out_rdata)
    );

    // --- CONTROL: one-shot pulses, decoded straight from avs_writedata ---
    assign start     = avs_write && (avs_address == AVS_WIDTH'(0)) && avs_writedata[0];
    assign load_done = avs_write && (avs_address == AVS_WIDTH'(0)) && avs_writedata[1];
    assign tile_ack  = avs_write && (avs_address == AVS_WIDTH'(0)) && avs_writedata[2];

    // --- A_DATA / B_DATA: unchanged from gemm_accelerator.sv ---
    genvar gi;
    generate
        for (gi = 0; gi < N; gi++) begin : g_data_write
            logic a_sel, b_sel;
            assign a_sel = avs_write && (avs_address >= AVS_WIDTH'(A_BASE + gi*N))
                                      && (avs_address <  AVS_WIDTH'(A_BASE + gi*N + N));
            assign b_sel = avs_write && (avs_address >= AVS_WIDTH'(B_BASE + gi*N))
                                      && (avs_address <  AVS_WIDTH'(B_BASE + gi*N + N));

            assign a_we[gi]    = a_sel;
            assign a_waddr[gi] = ADDR_W_ROW'(avs_address - AVS_WIDTH'(A_BASE + gi*N));
            assign a_wdata[gi] = avs_writedata[DATA_WIDTH-1:0];

            assign b_we[gi]    = b_sel;
            assign b_waddr[gi] = ADDR_W_ROW'(avs_address - AVS_WIDTH'(B_BASE + gi*N));
            assign b_wdata[gi] = avs_writedata[DATA_WIDTH-1:0];
        end
    endgenerate

    // --- BIAS_DATA write decode -- a single port, not N parallel ones:
    // the bias buffer is one activation_buffer instance addressed directly
    // by full output column (see quant_gemm_controller.sv), not N row
    // buffers like A/B. ---
    logic bias_sel;
    assign bias_sel = avs_write && (avs_address >= AVS_WIDTH'(BIAS_BASE))
                                 && (avs_address <  AVS_WIDTH'(BIAS_BASE + N_FULL));
    assign bias_we    = bias_sel;
    assign bias_waddr = BIAS_AW'(avs_address - AVS_WIDTH'(BIAS_BASE));
    assign bias_wdata = avs_writedata;   // full ACC_WIDTH value, no truncation

    // --- OUT_DATA read decode ---
    logic is_out_data_addr;
    assign is_out_data_addr = avs_read && (avs_address >= AVS_WIDTH'(OUT_BASE))
                                       && (avs_address <  AVS_WIDTH'(OUT_BASE + NN));
    assign out_re    = is_out_data_addr;
    assign out_raddr = $clog2(NN)'(avs_address - AVS_WIDTH'(OUT_BASE));

    // --- STATUS / TILE_INFO combinational read value for *this* cycle ---
    logic [31:0] status_readdata;
    always_comb begin
        status_readdata = 32'b0;
        case (avs_address)
            AVS_WIDTH'(1): status_readdata = {29'b0, tile_done, load_req, done};
            AVS_WIDTH'(2): status_readdata = {{(32-MT_WIDTH-NT_WIDTH-KT_WIDTH){1'b0}},
                                               m_tile, n_tile, k_tile};
            default:       status_readdata = 32'b0;
        endcase
    end

    // --- avs_readdata: uniform 2-cycle read latency across every address.
    // out_rdata already carries its 2 cycles of latency for free from
    // quant_gemm_controller's own pipeline (out_rdata reflects the
    // out_re/out_raddr driven *two* cycles ago); CONTROL/STATUS/TILE_INFO
    // are naturally combinational (0-latency), so they need *two* explicit
    // register stages here to match -- one more than gemm_accelerator.sv's
    // single stage, since this slave's data path is one stage deeper.
    // `sel_out_data_q2`/`status_readdata_q2` are what the final mux reads;
    // `_q1` is the one-cycle-old snapshot feeding into them. Platform
    // Designer's Avalon-MM "Read Latency" parameter for this slave must be
    // set to 2 to match.
    logic sel_out_data_q1, sel_out_data_q2;
    logic [31:0] status_readdata_q1, status_readdata_q2;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sel_out_data_q1    <= 1'b0;
            sel_out_data_q2    <= 1'b0;
            status_readdata_q1 <= 32'b0;
            status_readdata_q2 <= 32'b0;
        end else begin
            if (avs_read) begin
                sel_out_data_q1    <= is_out_data_addr;
                status_readdata_q1 <= status_readdata;
            end
            sel_out_data_q2    <= sel_out_data_q1;
            status_readdata_q2 <= status_readdata_q1;
        end
    end

    assign avs_readdata = sel_out_data_q2 ? 32'(out_rdata) : status_readdata_q2;

endmodule
