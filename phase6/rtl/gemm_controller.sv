// Phase 6 GEMM controller: walks an M_TILES x N_TILES x K_TILES grid of
// N x N tiles, driving phase5/rtl/feed_controller.sv once per tile and
// accumulating across the K dimension before draining each output tile.
//
// This module does not move any data itself -- it only decides *which*
// tile comes next and *whether* to clear or drain. Actually loading the
// row/col buffers with the right sub-matrix data, and reading a finished
// tile back out, is the caller's job (a testbench today; DMA once Phase 7
// lands). That split mirrors a real accelerator's control-plane
// (this module) vs. data-plane (DMA/host) separation.
//
// Handshake with the caller:
//   load_req  goes high while state==LOAD; the caller must write this
//             k-tile's A[m_tile][k_tile] row-slice and B[k_tile][n_tile]
//             column-slice into the row/col buffers (passthrough ports
//             below), then pulse load_done for one cycle.
//   tile_done goes high once an output tile's *last* k-tile has been
//             drained; m_tile/n_tile are still the just-finished tile's
//             indices at this point. The caller must read the N*N result
//             via out_re/out_raddr/out_rdata, then pulse tile_ack for one
//             cycle -- only then does the controller move on and
//             overwrite the output buffer with the next tile's results.
module gemm_controller #(
    parameter int N          = 4,   // tile size (must match feed_controller's array)
    parameter int DATA_WIDTH = 8,
    parameter int ACC_WIDTH  = 32,
    parameter int M_TILES    = 2,   // output rows, in tiles
    parameter int N_TILES    = 2,   // output cols, in tiles
    parameter int K_TILES    = 2    // reduction dimension, in tiles
) (
    input logic clk,
    input logic rst_n,

    input  logic start,   // begin the whole M_TILES x N_TILES x K_TILES GEMM
    output logic done,    // whole GEMM finished

    // Tile-load handshake (see module header).
    output logic                          load_req,
    output logic [$clog2(M_TILES)-1:0]    m_tile,
    output logic [$clog2(N_TILES)-1:0]    n_tile,
    output logic [$clog2(K_TILES)-1:0]    k_tile,
    input  logic                          load_done,

    // Passthrough to feed_controller's row/col buffer load ports.
    input logic                         a_we    [N],
    input logic [$clog2(N)-1:0]         a_waddr [N],
    input logic signed [DATA_WIDTH-1:0] a_wdata [N],
    input logic                         b_we    [N],
    input logic [$clog2(N)-1:0]         b_waddr [N],
    input logic signed [DATA_WIDTH-1:0] b_wdata [N],

    // Output-tile-ready handshake (see module header) -- passthrough to
    // feed_controller's output buffer read port.
    output logic                        tile_done,
    input  logic                        tile_ack,
    input  logic                            out_re,
    input  logic [$clog2(N*N)-1:0]          out_raddr,
    output logic signed [ACC_WIDTH-1:0]     out_rdata
);

    localparam int MT_WIDTH = $clog2(M_TILES);
    localparam int NT_WIDTH = $clog2(N_TILES);
    localparam int KT_WIDTH = $clog2(K_TILES);

    typedef enum logic [2:0] {IDLE, LOAD, RUN, TILE_DONE, ALL_DONE} state_t;
    state_t state;

    logic [MT_WIDTH-1:0] m_tile_r;
    logic [NT_WIDTH-1:0] n_tile_r;
    logic [KT_WIDTH-1:0] k_tile_r;
    logic                fc_start_r;

    assign m_tile   = m_tile_r;
    assign n_tile   = n_tile_r;
    assign k_tile   = k_tile_r;
    assign load_req  = (state == LOAD);
    assign tile_done = (state == TILE_DONE);

    // accumulate=0 only for k_tile==0 (a fresh output tile); last_k=1 only
    // for the final k-tile of this output tile. Both are stable throughout
    // LOAD, so they're still correct when fc_start_r pulses on the
    // following edge (see the LOAD case below).
    logic fc_accumulate, fc_last_k, fc_done;
    assign fc_accumulate = (k_tile_r != KT_WIDTH'(0));
    assign fc_last_k     = (k_tile_r == KT_WIDTH'(K_TILES - 1));

    feed_controller #(
        .N          (N),
        .DATA_WIDTH (DATA_WIDTH),
        .ACC_WIDTH  (ACC_WIDTH)
    ) fc (
        .clk        (clk),
        .rst_n      (rst_n),
        .start      (fc_start_r),
        .done       (fc_done),
        .accumulate (fc_accumulate),
        .last_k     (fc_last_k),
        .a_we       (a_we),
        .a_waddr    (a_waddr),
        .a_wdata    (a_wdata),
        .b_we       (b_we),
        .b_waddr    (b_waddr),
        .b_wdata    (b_wdata),
        .out_re     (out_re),
        .out_raddr  (out_raddr),
        .out_rdata  (out_rdata)
    );

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state      <= IDLE;
            m_tile_r   <= '0;
            n_tile_r   <= '0;
            k_tile_r   <= '0;
            fc_start_r <= 1'b0;
            done       <= 1'b0;
        end else begin
            fc_start_r <= 1'b0;   // default: one-cycle pulse unless set below

            case (state)
                IDLE: begin
                    done <= 1'b0;
                    if (start) begin
                        m_tile_r <= '0;
                        n_tile_r <= '0;
                        k_tile_r <= '0;
                        state    <= LOAD;
                    end
                end

                // Wait for the caller to load this (m_tile, n_tile, k_tile)
                // sub-matrix data into feed_controller's row/col buffers.
                LOAD: begin
                    if (load_done) begin
                        fc_start_r <= 1'b1;
                        state      <= RUN;
                    end
                end

                // Wait for feed_controller to finish this k-tile pass.
                RUN: begin
                    if (fc_done) begin
                        if (k_tile_r == KT_WIDTH'(K_TILES - 1)) begin
                            state <= TILE_DONE;
                        end else begin
                            k_tile_r <= k_tile_r + 1'b1;
                            state    <= LOAD;
                        end
                    end
                end

                // This output tile's psum has been drained into the output
                // buffer (last_k was 1 for the RUN pass that got us here).
                // Wait for the caller to read it out before moving on --
                // otherwise the next output tile's drain would overwrite
                // results the caller hasn't read yet.
                TILE_DONE: begin
                    if (tile_ack) begin
                        k_tile_r <= '0;
                        if (n_tile_r == NT_WIDTH'(N_TILES - 1)) begin
                            n_tile_r <= '0;
                            if (m_tile_r == MT_WIDTH'(M_TILES - 1)) begin
                                state <= ALL_DONE;
                                done  <= 1'b1;
                            end else begin
                                m_tile_r <= m_tile_r + 1'b1;
                                state    <= LOAD;
                            end
                        end else begin
                            n_tile_r <= n_tile_r + 1'b1;
                            state    <= LOAD;
                        end
                    end
                end

                ALL_DONE: begin
                    if (start) begin
                        m_tile_r <= '0;
                        n_tile_r <= '0;
                        k_tile_r <= '0;
                        done     <= 1'b0;
                        state    <= LOAD;
                    end
                end

                default: state <= IDLE;
            endcase
        end
    end

endmodule
