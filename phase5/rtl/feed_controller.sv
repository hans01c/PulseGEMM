// Phase 5 feed controller: the hardware FSM that replaces what
// phase4/tb/systolic_array_tb.sv's run_gemm() task currently does by hand
// (skewing a_in/b_in cycle-by-cycle from testbench variables), now sourced
// from real BRAM instead of a testbench array.
//
// Why N row buffers and N column buffers, not one shared buffer:
// systolic_array.sv needs all N elements of a_in (one per row) and all N
// elements of b_in (one per column) presented *simultaneously* every
// cycle, each row/column at a different point in its own skewed sequence.
// A single-port BRAM can only serve one address per cycle, so one shared
// activation_buffer cannot supply N different rows' data in the same
// cycle -- this design needs N independent activation_buffer instances
// (one per row, each holding that row's K=N elements) and N independent
// weight_buffer instances (one per column), matching how real systolic
// accelerators feed each row/column from its own local buffer or FIFO.
//
// Buffer read latency and the skew schedule:
// activation_buffer/weight_buffer are registered-read (1 cycle latency --
// see activation_buffer.sv's header). The original testbench fed a_in
// directly with zero latency, so its skew formula (row i's k-th element
// needed at array-cycle i+k) can't be applied unchanged: this controller
// must issue each buffer's read address *one cycle earlier* than the
// array-cycle that will consume it, using its own tick counter `ct`
// offset by one from the array's internal timeline (see the COMPUTE case
// below). Whenever a row/column has no valid element for the current
// array-cycle (outside its i..i+N-1 skew window), a_in/b_in must be
// forced to 0 -- exactly like run_gemm()'s `(k_a>=0 && k_a<N) ? ... : '0`
// ternary -- because an un-read buffer holds stale or (on real hardware)
// undefined data, not a clean zero. `a_valid_reg`/`b_valid_reg` carry that
// one-cycle-delayed validity flag to gate the mux.
module feed_controller #(
    parameter int N          = 4,   // array is N x N PEs (also each row/col buffer's depth)
    parameter int DATA_WIDTH = 8,   // INT8 operands
    parameter int ACC_WIDTH  = 32   // INT32 accumulator / output width
) (
    input logic clk,
    input logic rst_n,

    input  logic start,       // pulse for one cycle to begin a compute pass
    // Holds high once this pass's result is ready. Gated combinationally
    // with `start` (see `done_reg`/`assign done` below) so a caller that
    // asserts a new `start` sees `done` drop to 0 in that same cycle,
    // instead of one cycle later -- otherwise a caller checking `done` the
    // instant it raises `start` (as gemm_controller.sv does, moving
    // straight into its own next state) can catch a stale done==1 left
    // over from the *previous* pass, before this module's own registered
    // done has had a chance to clear.
    output logic done,

    // Phase 6 tiling controls, sampled at `start`:
    //   accumulate=1 skips the CLR state -- psum keeps whatever a previous
    //     k-tile pass left in it instead of zeroing, so this pass's result
    //     adds onto the running partial sum (see gemm_controller.sv).
    //   last_k=1 drains psum into the output buffer as usual when this
    //     pass finishes; last_k=0 leaves psum resident in the array (no
    //     drain) for the next k-tile pass to keep accumulating into.
    // A single, non-tiled caller (feed_controller_tb.sv) just ties both to
    // 1'b1 every time, reproducing the original always-clear/always-drain
    // behavior.
    input  logic accumulate,
    input  logic last_k,

    // Row (activation) buffer load ports -- host/testbench fills these
    // with one row each before pulsing start. N independent write ports,
    // one per row buffer.
    input logic                         a_we    [N],
    input logic [$clog2(N)-1:0]         a_waddr [N],
    input logic signed [DATA_WIDTH-1:0] a_wdata [N],

    // Column (weight) buffer load ports -- one per column buffer.
    input logic                         b_we    [N],
    input logic [$clog2(N)-1:0]         b_waddr [N],
    input logic signed [DATA_WIDTH-1:0] b_wdata [N],

    // Output read port -- host reads the finished tile back after `done`.
    input  logic                              out_re,
    input  logic [$clog2(N*N)-1:0]            out_raddr,
    output logic signed [ACC_WIDTH-1:0]       out_rdata
);

    localparam int ADDR_W_ROW = $clog2(N);
    localparam int ADDR_W_OUT = $clog2(N*N);
    localparam int CYCLES     = 3*(N-1) + 1;        // array-cycles needed, same formula as systolic_array_tb.sv
    localparam int CT_WIDTH   = $clog2(CYCLES+1);   // ct must represent 0..CYCLES inclusive

    typedef enum logic [2:0] {IDLE, CLR, COMPUTE, DRAIN, DONE} state_t;
    state_t state;

    logic [CT_WIDTH-1:0]   ct;
    logic [ADDR_W_OUT-1:0] drain_idx;
    logic                  last_k_reg;   // latched `last_k` for the pass in flight
    logic                  done_reg;     // see `assign done` below

    assign done = done_reg && !start;

    // --- Row/column buffers ---
    logic                          a_re    [N];
    logic [ADDR_W_ROW-1:0]         a_raddr [N];
    logic signed [DATA_WIDTH-1:0]  a_rdata [N];
    logic                          a_valid_reg [N];

    logic                          b_re    [N];
    logic [ADDR_W_ROW-1:0]         b_raddr [N];
    logic signed [DATA_WIDTH-1:0]  b_rdata [N];
    logic                          b_valid_reg [N];

    genvar gi;
    generate
        for (gi = 0; gi < N; gi++) begin : g_row_buf
            activation_buffer #(
                .DATA_WIDTH (DATA_WIDTH),
                .DEPTH      (N),
                .ADDR_WIDTH (ADDR_W_ROW)
            ) a_buf (
                .clk   (clk),
                .we    (a_we[gi]),
                .waddr (a_waddr[gi]),
                .wdata (a_wdata[gi]),
                .re    (a_re[gi]),
                .raddr (a_raddr[gi]),
                .rdata (a_rdata[gi])
            );

            // Issue this row's read one cycle ahead of when the array needs
            // it (see module header): valid iff ct >= gi (row gi hasn't
            // started yet otherwise) and ct - gi < N (row gi has no more
            // elements left).
            logic issue_valid;
            assign issue_valid = (state == COMPUTE) && (ct >= gi) && ((ct - gi) < N);
            assign a_re[gi]    = issue_valid;
            assign a_raddr[gi] = (ct - gi);

            always_ff @(posedge clk or negedge rst_n)
                if (!rst_n) a_valid_reg[gi] <= 1'b0;
                else        a_valid_reg[gi] <= issue_valid;
        end

        for (gi = 0; gi < N; gi++) begin : g_col_buf
            weight_buffer #(
                .DATA_WIDTH (DATA_WIDTH),
                .DEPTH      (N),
                .ADDR_WIDTH (ADDR_W_ROW)
            ) b_buf (
                .clk   (clk),
                .we    (b_we[gi]),
                .waddr (b_waddr[gi]),
                .wdata (b_wdata[gi]),
                .re    (b_re[gi]),
                .raddr (b_raddr[gi]),
                .rdata (b_rdata[gi])
            );

            logic issue_valid;
            assign issue_valid = (state == COMPUTE) && (ct >= gi) && ((ct - gi) < N);
            assign b_re[gi]    = issue_valid;
            assign b_raddr[gi] = (ct - gi);

            always_ff @(posedge clk or negedge rst_n)
                if (!rst_n) b_valid_reg[gi] <= 1'b0;
                else        b_valid_reg[gi] <= issue_valid;
        end
    endgenerate

    // --- Systolic array ---
    logic signed [DATA_WIDTH-1:0] arr_a_in [N];
    logic signed [DATA_WIDTH-1:0] arr_b_in [N];
    logic signed [ACC_WIDTH-1:0]  psum [N*N];
    logic array_en, array_clear;

    generate
        for (gi = 0; gi < N; gi++) begin : g_mux
            // Force 0 for rows/columns with no valid element in flight this
            // cycle -- see module header on why a_rdata/b_rdata alone isn't
            // enough.
            assign arr_a_in[gi] = a_valid_reg[gi] ? a_rdata[gi] : '0;
            assign arr_b_in[gi] = b_valid_reg[gi] ? b_rdata[gi] : '0;
        end
    endgenerate

    assign array_clear = (state == CLR);
    assign array_en    = (state == COMPUTE) && (ct >= 1);

    systolic_array #(
        .N          (N),
        .DATA_WIDTH (DATA_WIDTH),
        .ACC_WIDTH  (ACC_WIDTH)
    ) arr (
        .clk   (clk),
        .rst_n (rst_n),
        .en    (array_en),
        .clear (array_clear),
        .a_in  (arr_a_in),
        .b_in  (arr_b_in),
        .psum  (psum)
    );

    // --- Output buffer ---
    // Draining is inherently safe from the same-edge NBA race documented in
    // the phase2-5 testbenches: `state`/`psum` here are registered values
    // read combinationally by *another* module's logic on a *later* edge,
    // not a testbench procedurally sampling a signal in the same time step
    // it was scheduled to update -- ordinary synchronous RTL, not a race.
    logic                      ob_we;
    logic [ADDR_W_OUT-1:0]     ob_waddr;
    logic signed [ACC_WIDTH-1:0] ob_wdata;

    assign ob_we    = (state == DRAIN);
    assign ob_waddr = drain_idx;
    assign ob_wdata = psum[drain_idx];

    output_buffer #(
        .DATA_WIDTH (ACC_WIDTH),
        .DEPTH      (N*N),
        .ADDR_WIDTH (ADDR_W_OUT)
    ) obuf (
        .clk   (clk),
        .we    (ob_we),
        .waddr (ob_waddr),
        .wdata (ob_wdata),
        .re    (out_re),
        .raddr (out_raddr),
        .rdata (out_rdata)
    );

    // --- Main FSM ---
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state      <= IDLE;
            ct         <= '0;
            drain_idx  <= '0;
            done_reg   <= 1'b0;
            last_k_reg <= 1'b0;
        end else begin
            case (state)
                // IDLE and DONE both just wait for `start` and branch the
                // same way -- kept as two states (not merged) so `done`
                // reads 0 right after reset instead of only after a first
                // pass, matching the register-mapped STATUS.DONE model in
                // docs/hps_integration_guide.md.
                IDLE: begin
                    done_reg <= 1'b0;
                    if (start) begin
                        last_k_reg <= last_k;
                        if (accumulate) begin
                            ct    <= '0;
                            state <= COMPUTE;   // skip CLR: keep psum from the previous k-tile
                        end else begin
                            state <= CLR;
                        end
                    end
                end

                // One cycle to zero every PE's psum before this tile's feed
                // begins (mirrors run_gemm()'s `clear<=1; @(posedge clk);`).
                // Only reached when accumulate=0 -- i.e. this is k_tile==0
                // of a new output tile, not a continuation of one already
                // in progress.
                CLR: begin
                    ct    <= '0;
                    state <= COMPUTE;
                end

                // Runs ct = 0..CYCLES inclusive (CYCLES+1 ticks): one extra
                // tick versus the testbench's own CYCLES-tick loop, because
                // the first tick only issues buffer reads for array-cycle 0
                // and does not yet assert array_en (see array_en above).
                COMPUTE: begin
                    if (ct == CYCLES[CT_WIDTH-1:0]) begin
                        if (last_k_reg) begin
                            state     <= DRAIN;
                            drain_idx <= '0;
                        end else begin
                            // Not the last k-tile: leave psum resident in
                            // the array (no drain) for the next accumulate
                            // pass to add onto.
                            state    <= DONE;
                            done_reg <= 1'b1;
                        end
                    end else begin
                        ct <= ct + 1'b1;
                    end
                end

                DRAIN: begin
                    if (drain_idx == ADDR_W_OUT'(N*N - 1)) begin
                        state    <= DONE;
                        done_reg <= 1'b1;
                    end else begin
                        drain_idx <= drain_idx + 1'b1;
                    end
                end

                DONE: begin
                    if (start) begin
                        done_reg   <= 1'b0;
                        last_k_reg <= last_k;
                        if (accumulate) begin
                            ct    <= '0;
                            state <= COMPUTE;
                        end else begin
                            state <= CLR;
                        end
                    end
                end

                default: state <= IDLE;
            endcase
        end
    end

endmodule
