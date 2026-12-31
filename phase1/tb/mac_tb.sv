// Self-checking testbench for the INT8 MAC unit (phase1/rtl/mac.sv).
//
// Covers the Phase 1 completion criteria from the roadmap:
//   - testbench returns 32 for 1*4 + 2*5 + 3*6
//   - negative signed operands are accumulated correctly
// plus clear/hold behavior and the INT8 max-magnitude product boundary
// (-128 * -128 = 16384), which is the case that requires the product
// register to be 2*DATA_WIDTH bits wide instead of DATA_WIDTH bits.
`timescale 1ns/1ps

module mac_tb;

    localparam int  DATA_WIDTH = 8;
    localparam int  ACC_WIDTH  = 32;
    localparam time CLK_PERIOD = 10ns;

    // INT8 range boundaries, named so the overflow-boundary test reads
    // as "most negative INT8" instead of a magic literal.
    localparam logic signed [DATA_WIDTH-1:0] INT8_MIN = 8'sh80; // -128
    localparam logic signed [DATA_WIDTH-1:0] INT8_MAX = 8'sh7F; // +127

    logic clk;
    logic rst_n;
    logic en;
    logic clear;
    logic signed [DATA_WIDTH-1:0] a;
    logic signed [DATA_WIDTH-1:0] b;
    logic signed [ACC_WIDTH-1:0]  psum;

    int errors = 0;
    int checks = 0;

    mac #(
        .DATA_WIDTH (DATA_WIDTH),
        .ACC_WIDTH  (ACC_WIDTH)
    ) dut (
        .clk   (clk),
        .rst_n (rst_n),
        .en    (en),
        .clear (clear),
        .a     (a),
        .b     (b),
        .psum  (psum)
    );

    // 100 MHz clock.
    initial clk = 1'b0;
    always #(CLK_PERIOD/2) clk = ~clk;

    // Drive one a*b accumulate on the next rising edge, then de-assert en.
    // Inputs are set with a non-blocking assignment so they settle well
    // before the following posedge and never race the DUT's own always_ff.
    task automatic do_mac(input logic signed [DATA_WIDTH-1:0] a_in,
                           input logic signed [DATA_WIDTH-1:0] b_in);
        a  <= a_in;
        b  <= b_in;
        en <= 1'b1;
        @(posedge clk);
        en <= 1'b0;
    endtask

    // Compare psum against an expected value and log a PASS/FAIL line.
    task automatic check_psum(input logic signed [ACC_WIDTH-1:0] expected,
                               input string name);
        checks++;
        if (psum !== expected) begin
            errors++;
            $error("[FAIL] %s: psum = %0d, expected %0d", name, psum, expected);
        end else begin
            $display("[PASS] %s: psum = %0d", name, psum);
        end
    endtask

    initial begin
        // --- Reset ---
        rst_n = 1'b0;
        en    = 1'b0;
        clear = 1'b0;
        a     = '0;
        b     = '0;
        repeat (2) @(posedge clk);
        rst_n = 1'b1;
        @(posedge clk);
        check_psum(32'sd0, "reset clears psum");

        // --- Test 1: roadmap example, 1*4 + 2*5 + 3*6 = 32 ---
        do_mac(8'sd1, 8'sd4);
        @(posedge clk);
        do_mac(8'sd2, 8'sd5);
        @(posedge clk);
        do_mac(8'sd3, 8'sd6);
        @(posedge clk);
        check_psum(32'sd32, "1*4 + 2*5 + 3*6 == 32");

        // --- Test 2: clear starts a fresh accumulation ---
        clear <= 1'b1;
        @(posedge clk);
        clear <= 1'b0;
        @(posedge clk);
        check_psum(32'sd0, "clear resets psum to 0");

        // --- Test 3: negative operands ---
        // -1*4 = -4, -2*-5 = 10, 3*-6 = -18  =>  -4 + 10 - 18 = -12
        do_mac(-8'sd1, 8'sd4);
        @(posedge clk);
        do_mac(-8'sd2, -8'sd5);
        @(posedge clk);
        do_mac(8'sd3, -8'sd6);
        @(posedge clk);
        check_psum(-32'sd12, "negative operands: -4 + 10 - 18 == -12");

        // --- Test 4: en=0 must hold psum steady even if a/b change ---
        a  <= INT8_MAX;
        b  <= INT8_MAX;
        en <= 1'b0;
        @(posedge clk);
        check_psum(-32'sd12, "en=0 holds psum steady");

        // --- Test 5: max-magnitude product boundary ---
        // INT8_MIN * INT8_MIN = (-128)*(-128) = 16384, which needs 16 bits
        // and would be wrong if `product` were only DATA_WIDTH bits wide.
        clear <= 1'b1;
        @(posedge clk);
        clear <= 1'b0;
        @(posedge clk);
        do_mac(INT8_MIN, INT8_MIN);
        @(posedge clk);
        check_psum(32'sd16384, "INT8_MIN * INT8_MIN == 16384");

        // --- Summary ---
        if (errors == 0)
            $display("\n=== ALL %0d CHECKS PASSED ===\n", checks);
        else
            $display("\n=== %0d/%0d CHECKS FAILED ===\n", errors, checks);

        $finish;
    end

endmodule
