// Phase 7 Avalon-MM slave wrapper around phase6/rtl/gemm_controller.sv --
// the one module Linux is allowed to see (see docs/hps_integration_guide.md
// section 1). Everything below is register-mapped, word-addressed
// (avs_address counts 32-bit words, not bytes -- matches the guide's
// `6'h04: A00` convention), matching the "per-element registers" milestone
// the guide describes before DMA/tiling-over-a-bus is introduced.
//
// Register map (word address, all registers 32-bit):
//   0            CONTROL   write: bit0=start, bit1=load_done, bit2=tile_ack
//   1            STATUS    read:  bit0=done,  bit1=load_req,  bit2=tile_done
//   2            TILE_INFO read:  {m_tile, n_tile, k_tile} packed low-to-high
//   4  .. 4+NN-1        A_DATA[0..NN-1]   write: A[m_tile][k_tile] row-slice,
//                                         idx = row*N + k
//   4+NN .. 4+2NN-1     B_DATA[0..NN-1]   write: B[k_tile][n_tile] col-slice,
//                                         idx = col*N + k
//   4+2NN .. 4+3NN-1    OUT_DATA[0..NN-1] read:  finished tile's C[i][j],
//                                         idx = i*N + j
// (NN = N*N; 16 for the default N=4.)
//
// Host sequence (see phase7/sw/gemm_test.c): poll STATUS.load_req -> write
// A_DATA/B_DATA (N*N words each) -> pulse CONTROL.load_done -> repeat per
// k-tile -> poll STATUS.tile_done -> read OUT_DATA (N*N words) -> pulse
// CONTROL.tile_ack -> repeat per output tile -> poll STATUS.done.
//
// Read latency: this slave has a *uniform* 1-cycle read latency on every
// address (avs_readdata reflects the avs_address/avs_read presented on the
// *previous* cycle) -- see the note above `avs_readdata`'s assignment for
// why. When wiring this into Platform Designer, set this Avalon-MM slave's
// "Read Latency" to 1.
module gemm_accelerator #(
    parameter int N          = 4,
    parameter int DATA_WIDTH = 8,
    parameter int ACC_WIDTH  = 32,
    parameter int M_TILES    = 2,
    parameter int N_TILES    = 2,
    parameter int K_TILES    = 2,
    parameter int AVS_WIDTH  = 8   // avs_address width (word address)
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
    localparam int ADDR_W_ROW = $clog2(N);
    localparam int MT_WIDTH   = $clog2(M_TILES);
    localparam int NT_WIDTH   = $clog2(N_TILES);
    localparam int KT_WIDTH   = $clog2(K_TILES);

    localparam int A_BASE   = 4;
    localparam int B_BASE   = A_BASE + NN;
    localparam int OUT_BASE = B_BASE + NN;

    // --- gemm_controller instance and its passthrough ports ---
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

    logic tile_done, tile_ack;
    logic                          out_re;
    logic [$clog2(NN)-1:0]         out_raddr;
    logic signed [ACC_WIDTH-1:0]   out_rdata;

    gemm_controller #(
        .N          (N),
        .DATA_WIDTH (DATA_WIDTH),
        .ACC_WIDTH  (ACC_WIDTH),
        .M_TILES    (M_TILES),
        .N_TILES    (N_TILES),
        .K_TILES    (K_TILES)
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

    // --- A_DATA / B_DATA: decode word address into (row-or-col, local k),
    // pulse exactly that one row/column buffer's `we` for this cycle. ---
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

    // --- avs_readdata: uniform 1-cycle read latency across every address.
    // OUT_DATA addresses already get their 1 cycle of latency for free from
    // output_buffer's own registered read (out_rdata reflects the
    // out_re/out_raddr driven *last* cycle); CONTROL/STATUS/TILE_INFO are
    // naturally combinational (0-latency), so they need one explicit
    // register stage added here to match. `sel_out_data_q` remembers which
    // source last cycle's request wanted, so this cycle's avs_readdata
    // mux picks the right one. Platform Designer's Avalon-MM "Read Latency"
    // parameter for this slave must be set to 1 to match.
    logic sel_out_data_q;
    logic [31:0] status_readdata_q;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sel_out_data_q    <= 1'b0;
            status_readdata_q <= 32'b0;
        end else if (avs_read) begin
            sel_out_data_q    <= is_out_data_addr;
            status_readdata_q <= status_readdata;
        end
    end

    assign avs_readdata = sel_out_data_q ? 32'(out_rdata) : status_readdata_q;

endmodule
