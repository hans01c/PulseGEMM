// Self-checking testbench for the feed controller (phase5/rtl/feed_controller.sv).
//
// Loads the row/column buffers directly (standing in for the host/DMA
// writes Phase 7 will eventually drive), pulses start, waits for done,
// then reads the output buffer back and compares against the same
// triple-loop GEMM reference model phase4/tb/systolic_array_tb.sv uses --
// this is the same verification methodology, just exercised through real
// buffers and a real FSM instead of testbench-driven a_in/b_in.
//
// Also runs a second pass back-to-back to confirm the FSM can be
// re-triggered from DONE without a reset in between (DONE -> CLR on the
// next start).
`timescale 1ns/1ps

module feed_controller_tb;

    localparam int  N          = 4;
    localparam int  DATA_WIDTH = 8;
    localparam int  ACC_WIDTH  = 32;
    localparam int  ADDR_W_ROW = $clog2(N);
    localparam int  ADDR_W_OUT = $clog2(N*N);
    localparam time CLK_PERIOD = 10ns;

    logic clk;
    logic rst_n;
    logic start;
    logic done;

    logic                         a_we    [N];
    logic [ADDR_W_ROW-1:0]        a_waddr [N];
    logic signed [DATA_WIDTH-1:0] a_wdata [N];
    logic                         b_we    [N];
    logic [ADDR_W_ROW-1:0]        b_waddr [N];
    logic signed [DATA_WIDTH-1:0] b_wdata [N];

    logic                          out_re;
    logic [ADDR_W_OUT-1:0]         out_raddr;
    logic signed [ACC_WIDTH-1:0]   out_rdata;

    int errors = 0;
    int checks = 0;

    feed_controller #(
        .N          (N),
        .DATA_WIDTH (DATA_WIDTH),
        .ACC_WIDTH  (ACC_WIDTH)
    ) dut (
        .clk        (clk),
        .rst_n      (rst_n),
        .start      (start),
        .done       (done),
        .accumulate (1'b0),   // single-tile caller: always clear psum first
        .last_k     (1'b1),   // single-tile caller: always drain when done
        .a_we      (a_we),
        .a_waddr   (a_waddr),
        .a_wdata   (a_wdata),
        .b_we      (b_we),
        .b_waddr   (b_waddr),
        .b_wdata   (b_wdata),
        .out_re    (out_re),
        .out_raddr (out_raddr),
        .out_rdata (out_rdata)
    );

    // 100 MHz clock.
    initial clk = 1'b0;
    always #(CLK_PERIOD/2) clk = ~clk;

    task automatic check_val(input logic signed [ACC_WIDTH-1:0] actual,
                              input logic signed [ACC_WIDTH-1:0] expected,
                              input string name);
        checks++;
        if (actual !== expected) begin
            errors++;
            $error("[FAIL] %s: got %0d, expected %0d", name, actual, expected);
        end else begin
            $display("[PASS] %s: got %0d", name, actual);
        end
    endtask

    // Load mat_a row-by-row and mat_b column-by-column into the N row/col
    // buffers, N elements each -- all N buffers' address k written in
    // parallel per cycle, so this takes N cycles total, not N*N.
    task automatic load_buffers(input logic signed [DATA_WIDTH-1:0] mat_a [N][N],
                                 input logic signed [DATA_WIDTH-1:0] mat_b [N][N]);
        for (int k = 0; k < N; k++) begin
            for (int i = 0; i < N; i++) begin
                a_we[i]    <= 1'b1;
                a_waddr[i] <= k[ADDR_W_ROW-1:0];
                a_wdata[i] <= mat_a[i][k];
                b_we[i]    <= 1'b1;
                b_waddr[i] <= k[ADDR_W_ROW-1:0];
                b_wdata[i] <= mat_b[k][i];
            end
            @(posedge clk);
        end
        for (int i = 0; i < N; i++) begin
            a_we[i] <= 1'b0;
            b_we[i] <= 1'b0;
        end
    endtask

    task automatic run_and_check(input logic signed [DATA_WIDTH-1:0] mat_a [N][N],
                                  input logic signed [DATA_WIDTH-1:0] mat_b [N][N],
                                  input string name);
        logic signed [ACC_WIDTH-1:0] expected [N][N];

        for (int i = 0; i < N; i++)
            for (int j = 0; j < N; j++) begin
                expected[i][j] = '0;
                for (int k = 0; k < N; k++)
                    expected[i][j] += mat_a[i][k] * mat_b[k][j];
            end

        load_buffers(mat_a, mat_b);

        start <= 1'b1;
        @(posedge clk);
        // Settle past this edge's `done <= 1'b0` update (DUT's DONE->CLR
        // transition) before polling -- otherwise the loop's first check
        // races the DUT's own always_ff and can still see the previous
        // pass's stale done==1, exiting immediately without ever waiting
        // for this pass to actually finish.
        #1;
        start <= 1'b0;

        // Poll done. A bounded wait so a stuck FSM fails loudly instead of
        // hanging the simulation forever.
        for (int guard = 0; guard < 100 && !done; guard++)
            @(posedge clk);
        checks++;
        if (!done) begin
            errors++;
            $error("[FAIL] %s: done never asserted", name);
        end else begin
            $display("[PASS] %s: done asserted", name);
        end

        for (int i = 0; i < N; i++) begin
            for (int j = 0; j < N; j++) begin
                out_re    <= 1'b1;
                out_raddr <= ADDR_W_OUT'(i * N + j);
                @(posedge clk);
                #1;   // settle past this edge's rdata <= mem[raddr] update --
                      // reading out_rdata immediately would race the DUT's
                      // own always_ff (same lesson as activation_buffer_tb).
                check_val(out_rdata, expected[i][j], $sformatf("%s: C[%0d][%0d]", name, i, j));
            end
        end
        out_re <= 1'b0;
    endtask

    logic signed [DATA_WIDTH-1:0] identity [N][N];
    logic signed [DATA_WIDTH-1:0] mat_a1   [N][N];
    logic signed [DATA_WIDTH-1:0] mat_a2   [N][N];
    logic signed [DATA_WIDTH-1:0] mat_b2   [N][N];
    int seed;

    initial begin
        // --- Reset ---
        rst_n = 1'b0;
        start = 1'b0;
        out_re = 1'b0;
        out_raddr = '0;
        for (int i = 0; i < N; i++) begin
            a_we[i] = 1'b0; a_waddr[i] = '0; a_wdata[i] = '0;
            b_we[i] = 1'b0; b_waddr[i] = '0; b_wdata[i] = '0;
        end
        repeat (2) @(posedge clk);
        rst_n = 1'b1;
        @(posedge clk);

        // --- Test 1: A x I = A (roadmap's first verification step) ---
        for (int i = 0; i < N; i++) begin
            for (int j = 0; j < N; j++) begin
                identity[i][j] = (i == j) ? 8'sd1 : 8'sd0;
                mat_a1[i][j]   = i * N + j + 1;   // 1..16, arbitrary and well within INT8
            end
        end
        run_and_check(mat_a1, identity, "A x I = A");

        // --- Test 2: randomized matrices, reproducible via a fixed seed.
        // Runs immediately after Test 1 without a reset, to confirm the
        // FSM re-triggers correctly from DONE on the next start pulse. ---
        seed = 32'hC0FFEE;
        for (int i = 0; i < N; i++)
            for (int j = 0; j < N; j++) begin
                mat_a2[i][j] = $random(seed);
                mat_b2[i][j] = $random(seed);
            end
        run_and_check(mat_a2, mat_b2, "random matrices (no reset since Test 1)");

        // --- Summary ---
        if (errors == 0)
            $display("\n=== ALL %0d CHECKS PASSED ===\n", checks);
        else
            $display("\n=== %0d/%0d CHECKS FAILED ===\n", errors, checks);

        $finish;
    end

endmodule
