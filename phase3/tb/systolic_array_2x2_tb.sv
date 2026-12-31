// Self-checking testbench for the 2x2 systolic array (phase3/rtl/systolic_array_2x2.sv).
//
// Reference matrices (roadmap Phase 3):
//   A = [1 2]   B = [5 6]   C = A*B = [19 22]
//       [3 4]       [7 8]             [43 50]
//
// --- How A and B move through the array, clock by clock ---
// a_in0/a_in1 enter the LEFT edge (one value per row per cycle) and hop
// one column per cycle (a_01 = pe00.a_out feeds pe01.a_in, etc).
// b_in0/b_in1 enter the TOP edge (one value per column per cycle) and hop
// one row per cycle (b_10 = pe00.b_out feeds pe10.b_in, etc).
// psum never moves (output-stationary): pe[i][j].psum accumulates
// a_in*b_in on every cycle en is high, converging on C[i][j].
//
// For pe[i][j] to multiply the correct pair of elements together on a
// given cycle, A[i][k] and B[k][j] must arrive at pe[i][j] on the SAME
// cycle for every k. Because a_in takes j hops to reach column j and
// b_in takes i hops to reach row i, this only happens if row i's A
// sequence is fed starting i cycles late, and column j's B sequence is
// fed starting j cycles late ("skewing"). Test 1 below drives exactly
// that: row0=[1,2,0,0], row1=[0,3,4,0], col0=[5,7,0,0], col1=[0,6,8,0].
//
// Test 2 demonstrates the roadmap's "Key Question": feeding every row
// and column starting at cycle 0 (no skew) does NOT produce A*B. It
// only happens to work on the diagonal PEs (00, 11) here -- pe01 and
// pe10 silently multiply mismatched (i,k)/(k,j) pairs and come out wrong.
`timescale 1ns/1ps

module systolic_array_2x2_tb;

    localparam int  DATA_WIDTH = 8;
    localparam int  ACC_WIDTH  = 32;
    localparam time CLK_PERIOD = 10ns;

    logic clk;
    logic rst_n;
    logic en;
    logic clear;
    logic signed [DATA_WIDTH-1:0] a_in0, a_in1;
    logic signed [DATA_WIDTH-1:0] b_in0, b_in1;
    logic signed [ACC_WIDTH-1:0]  psum00, psum01, psum10, psum11;

    int errors = 0;
    int checks = 0;

    systolic_array_2x2 #(
        .DATA_WIDTH (DATA_WIDTH),
        .ACC_WIDTH  (ACC_WIDTH)
    ) dut (
        .clk    (clk),
        .rst_n  (rst_n),
        .en     (en),
        .clear  (clear),
        .a_in0  (a_in0),
        .a_in1  (a_in1),
        .b_in0  (b_in0),
        .b_in1  (b_in1),
        .psum00 (psum00),
        .psum01 (psum01),
        .psum10 (psum10),
        .psum11 (psum11)
    );

    // 100 MHz clock.
    initial clk = 1'b0;
    always #(CLK_PERIOD/2) clk = ~clk;

    // Drive one cycle's four operands on the next rising edge. Non-blocking
    // assignment settles well before the edge, same pattern as phase1/tb
    // and phase2/tb, so it never races the DUT's own always_ff blocks.
    task automatic drive(input logic signed [DATA_WIDTH-1:0] a0_val,
                          input logic signed [DATA_WIDTH-1:0] a1_val,
                          input logic signed [DATA_WIDTH-1:0] b0_val,
                          input logic signed [DATA_WIDTH-1:0] b1_val,
                          input logic en_val);
        a_in0 <= a0_val;
        a_in1 <= a1_val;
        b_in0 <= b0_val;
        b_in1 <= b1_val;
        en    <= en_val;
        @(posedge clk);
        // Settle past this edge's NBA updates before the caller reads
        // psumXX -- otherwise the read can race the DUT's own always_ff
        // (triggered by this same edge) and see the stale value.
        #1;
    endtask

    task automatic check_eq(input logic signed [ACC_WIDTH-1:0] actual,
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

    // Used only by the Test 2 demonstration, where a mismatch is the
    // expected (correct) outcome -- it proves the un-skewed feed is wrong.
    task automatic check_ne(input logic signed [ACC_WIDTH-1:0] actual,
                             input logic signed [ACC_WIDTH-1:0] correct_value,
                             input string name);
        checks++;
        if (actual === correct_value) begin
            errors++;
            $error("[FAIL] %s: got %0d, expected it to DIFFER from the correct value %0d (skew is required!)",
                    name, actual, correct_value);
        end else begin
            $display("[PASS] %s: got %0d (correctly wrong -- differs from %0d, proving skew matters)",
                      name, actual, correct_value);
        end
    endtask

    initial begin
        // --- Reset ---
        rst_n = 1'b0;
        en    = 1'b0;
        clear = 1'b0;
        a_in0 = '0; a_in1 = '0;
        b_in0 = '0; b_in1 = '0;
        repeat (2) @(posedge clk);
        rst_n = 1'b1;
        @(posedge clk);
        check_eq(psum00, 32'sd0, "reset clears psum00");
        check_eq(psum01, 32'sd0, "reset clears psum01");
        check_eq(psum10, 32'sd0, "reset clears psum10");
        check_eq(psum11, 32'sd0, "reset clears psum11");

        // --- Test 1: skewed feed produces A*B (roadmap completion criteria) ---
        // row0 = [1, 2, -, -]   (starts cycle 0)
        // row1 = [-, 3, 4, -]   (starts cycle 1: skewed by 1 row-hop)
        // col0 = [5, 7, -, -]   (starts cycle 0)
        // col1 = [-, 6, 8, -]   (starts cycle 1: skewed by 1 col-hop)
        drive(8'sd1, 8'sd0, 8'sd5, 8'sd0, 1'b1);   // cycle 0
        drive(8'sd2, 8'sd3, 8'sd7, 8'sd6, 1'b1);   // cycle 1
        drive(8'sd0, 8'sd4, 8'sd0, 8'sd8, 1'b1);   // cycle 2
        drive(8'sd0, 8'sd0, 8'sd0, 8'sd0, 1'b1);   // cycle 3: drain the last product into pe11
        check_eq(psum00, 32'sd19, "C[0][0] == 1*5 + 2*7 == 19");
        check_eq(psum01, 32'sd22, "C[0][1] == 1*6 + 2*8 == 22");
        check_eq(psum10, 32'sd43, "C[1][0] == 3*5 + 4*7 == 43");
        check_eq(psum11, 32'sd50, "C[1][1] == 3*6 + 4*8 == 50");

        // --- Test 2: un-skewed feed (Key Question demonstration) ---
        // Same A, B values, but every row/column starts at cycle 0. Restart
        // from a clean array first.
        clear <= 1'b1;
        @(posedge clk);
        clear <= 1'b0;
        @(posedge clk);

        drive(8'sd1, 8'sd3, 8'sd5, 8'sd6, 1'b1);   // cycle 0: both rows, both cols start together
        drive(8'sd2, 8'sd4, 8'sd7, 8'sd8, 1'b1);   // cycle 1
        drive(8'sd0, 8'sd0, 8'sd0, 8'sd0, 1'b1);   // cycle 2: drain

        // pe00 (i=0,j=0) and pe11 (i=1,j=1) happen to land on the diagonal
        // (i==j), where the hop-count mismatch cancels out -- they are
        // "accidentally" correct even without skewing.
        check_eq(psum00, 32'sd19, "pe00 diagonal (i==j): still correct without skew");
        check_eq(psum11, 32'sd50, "pe11 diagonal (i==j): still correct without skew");

        // pe01 (i=0,j=1) and pe10 (i=1,j=0) are off-diagonal: without the
        // skew, they multiply A[i][k] against B[k'][j] for mismatched k/k'.
        check_ne(psum01, 32'sd22, "pe01 off-diagonal: un-skewed feed multiplies mismatched k, NOT C[0][1]");
        check_ne(psum10, 32'sd43, "pe10 off-diagonal: un-skewed feed multiplies mismatched k, NOT C[1][0]");

        // --- Summary ---
        if (errors == 0)
            $display("\n=== ALL %0d CHECKS PASSED ===\n", checks);
        else
            $display("\n=== %0d/%0d CHECKS FAILED ===\n", errors, checks);

        $finish;
    end

endmodule
