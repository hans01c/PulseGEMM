// Self-checking testbench for the systolic Processing Element (phase2/rtl/pe.sv).
//
// Covers the Phase 2 completion criteria from the roadmap:
//   - a_in appears on a_out exactly one clock cycle later (b_in/b_out likewise)
//   - the accumulate side reproduces the Phase 1 result: 1*4 + 2*5 + 3*6 = 32
// plus the two behaviors that distinguish a PE from a bare MAC:
//   - dataflow forwarding (a_out/b_out) keeps moving even while en=0
//   - clear resets this PE's local psum without disturbing operands in flight
`timescale 1ns/1ps

module pe_tb;

    localparam int  DATA_WIDTH = 8;
    localparam int  ACC_WIDTH  = 32;
    localparam time CLK_PERIOD = 10ns;

    logic clk;
    logic rst_n;
    logic en;
    logic clear;
    logic signed [DATA_WIDTH-1:0] a_in;
    logic signed [DATA_WIDTH-1:0] b_in;
    logic signed [DATA_WIDTH-1:0] a_out;
    logic signed [DATA_WIDTH-1:0] b_out;
    logic signed [ACC_WIDTH-1:0]  psum;

    int errors = 0;
    int checks = 0;

    pe #(
        .DATA_WIDTH (DATA_WIDTH),
        .ACC_WIDTH  (ACC_WIDTH)
    ) dut (
        .clk   (clk),
        .rst_n (rst_n),
        .en    (en),
        .clear (clear),
        .a_in  (a_in),
        .b_in  (b_in),
        .a_out (a_out),
        .b_out (b_out),
        .psum  (psum)
    );

    // 100 MHz clock.
    initial clk = 1'b0;
    always #(CLK_PERIOD/2) clk = ~clk;

    // Drive one cycle's a_in/b_in/en on the next rising edge. Inputs are set
    // with a non-blocking assignment so they settle well before the
    // following posedge and never race the DUT's own always_ff (same
    // pattern as phase1/tb/mac_tb.sv).
    task automatic drive(input logic signed [DATA_WIDTH-1:0] a_val,
                          input logic signed [DATA_WIDTH-1:0] b_val,
                          input logic en_val);
        a_in <= a_val;
        b_in <= b_val;
        en   <= en_val;
        @(posedge clk);
        // Settle past this edge's NBA updates before the caller reads
        // a_out/b_out/psum -- otherwise the read can race the DUT's own
        // always_ff (triggered by this same edge) and see the stale value.
        #1;
    endtask

    // Compare an actual value against an expected value and log a PASS/FAIL line.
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

    initial begin
        // --- Reset ---
        rst_n = 1'b0;
        en    = 1'b0;
        clear = 1'b0;
        a_in  = '0;
        b_in  = '0;
        repeat (2) @(posedge clk);
        rst_n = 1'b1;
        @(posedge clk);
        check_val(psum,  32'sd0, "reset clears psum");
        check_val(a_out, 8'sd0,  "reset clears a_out");
        check_val(b_out, 8'sd0,  "reset clears b_out");

        // --- Test 1: pure dataflow forwarding (roadmap completion criteria) ---
        // Cycle 1: a_in = 5  =>  Cycle 2: a_out = 5 (same for b_in/b_out).
        // en=0 here to also show forwarding does not depend on en.
        drive(8'sd5, 8'sd9, 1'b0);
        check_val(a_out, 8'sd5,  "a_out == a_in from the previous cycle");
        check_val(b_out, 8'sd9,  "b_out == b_in from the previous cycle");
        check_val(psum,  32'sd0, "psum stays 0: en was 0, nothing accumulated");

        // --- Test 2: accumulate while forwarding (Phase 1 MAC example) ---
        // 1*4 + 2*5 + 3*6 = 32, with a_out/b_out checked one cycle behind
        // the operands that produced the running psum.
        drive(8'sd1, 8'sd4, 1'b1);
        check_val(a_out, 8'sd1,   "a_out == 1 (this cycle's a_in, forwarded)");
        check_val(b_out, 8'sd4,   "b_out == 4 (this cycle's b_in, forwarded)");
        check_val(psum,  32'sd4,  "psum == 1*4 == 4");

        drive(8'sd2, 8'sd5, 1'b1);
        check_val(a_out, 8'sd2,   "a_out == 2");
        check_val(b_out, 8'sd5,   "b_out == 5");
        check_val(psum,  32'sd14, "psum == 4 + 2*5 == 14");

        drive(8'sd3, 8'sd6, 1'b1);
        check_val(a_out, 8'sd3,   "a_out == 3");
        check_val(b_out, 8'sd6,   "b_out == 6");
        check_val(psum,  32'sd32, "1*4 + 2*5 + 3*6 == 32");

        // --- Test 3: en=0 holds psum, but forwarding keeps moving ---
        // This is the key PE-vs-MAC distinction: the dataflow pipeline is
        // not gated by en, only the local accumulate is.
        drive(8'sd7, 8'sd8, 1'b0);
        check_val(psum,  32'sd32, "en=0 holds psum steady");
        check_val(a_out, 8'sd7,   "a_out keeps forwarding even while en=0");
        check_val(b_out, 8'sd8,   "b_out keeps forwarding even while en=0");

        // --- Test 4: clear resets local psum without stopping the pipe ---
        // Simulates the start of a new output tile: this PE's accumulator
        // restarts at 0, but a_in/b_in already in flight must still reach
        // a_out/b_out for the downstream PE.
        clear <= 1'b1;
        a_in  <= 8'sd11;
        b_in  <= 8'sd12;
        en    <= 1'b0;
        @(posedge clk);
        #1;   // see the note in drive() -- same same-edge NBA race
        clear <= 1'b0;
        check_val(psum,  32'sd0,  "clear resets psum to 0");
        check_val(a_out, 8'sd11,  "a_out still forwards during clear");
        check_val(b_out, 8'sd12,  "b_out still forwards during clear");

        // --- Test 5: max-magnitude product boundary (Phase 1 regression) ---
        // INT8_MIN * INT8_MIN = (-128)*(-128) = 16384, which needs 16 bits.
        drive(-8'sd128, -8'sd128, 1'b1);
        check_val(psum, 32'sd16384, "INT8_MIN * INT8_MIN == 16384 through the PE's MAC");

        // --- Summary ---
        if (errors == 0)
            $display("\n=== ALL %0d CHECKS PASSED ===\n", checks);
        else
            $display("\n=== %0d/%0d CHECKS FAILED ===\n", errors, checks);

        $finish;
    end

endmodule
