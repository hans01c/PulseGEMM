// Self-checking testbench for the output buffer (phase5/rtl/output_buffer.sv).
//
// Same structural checks as activation_buffer_tb/weight_buffer_tb (write,
// read-back, hold, overwrite, pipelined streaming), but exercised at
// ACC_WIDTH (32-bit) with values well outside INT8 range -- e.g. 700000 --
// to confirm this buffer actually stores full accumulator results, not
// truncated operands. DEPTH=16 stands in for one drained 4x4 tile's worth
// of psum[0..15] (see phase4/rtl/systolic_array.sv), written one at a time
// the way a future gemm_controller's DRAIN state would.
`timescale 1ns/1ps

module output_buffer_tb;

    localparam int  DATA_WIDTH = 32;
    localparam int  DEPTH      = 16;
    localparam int  ADDR_WIDTH = $clog2(DEPTH);
    localparam time CLK_PERIOD = 10ns;

    logic clk;
    logic we;
    logic [ADDR_WIDTH-1:0] waddr;
    logic signed [DATA_WIDTH-1:0] wdata;
    logic re;
    logic [ADDR_WIDTH-1:0] raddr;
    logic signed [DATA_WIDTH-1:0] rdata;

    int errors = 0;
    int checks = 0;

    output_buffer #(
        .DATA_WIDTH (DATA_WIDTH),
        .DEPTH      (DEPTH),
        .ADDR_WIDTH (ADDR_WIDTH)
    ) dut (
        .clk   (clk),
        .we    (we),
        .waddr (waddr),
        .wdata (wdata),
        .re    (re),
        .raddr (raddr),
        .rdata (rdata)
    );

    // 100 MHz clock.
    initial clk = 1'b0;
    always #(CLK_PERIOD/2) clk = ~clk;

    task automatic write_word(input logic [ADDR_WIDTH-1:0] addr,
                               input logic signed [DATA_WIDTH-1:0] data);
        we    <= 1'b1;
        waddr <= addr;
        wdata <= data;
        @(posedge clk);
        we <= 1'b0;
    endtask

    task automatic check_val(input logic signed [DATA_WIDTH-1:0] actual,
                              input logic signed [DATA_WIDTH-1:0] expected,
                              input string name);
        checks++;
        if (actual !== expected) begin
            errors++;
            $error("[FAIL] %s: got %0d, expected %0d", name, actual, expected);
        end else begin
            $display("[PASS] %s: got %0d", name, actual);
        end
    endtask

    // A stand-in "drained psum" pattern: spans well past INT8's +-127 range
    // (up to ~700000) to prove this buffer holds full 32-bit accumulator
    // results, not just truncated 8-bit operands.
    function automatic logic signed [DATA_WIDTH-1:0] psum_pattern(input int i);
        return (i * 100000) - 500000;
    endfunction

    initial begin
        // --- Init: hold everything idle for one cycle before use. ---
        we    = 1'b0;
        re    = 1'b0;
        waddr = '0;
        wdata = '0;
        raddr = '0;
        @(posedge clk);

        // --- Test 1: simulate a drain sequence -- one psum[i] captured per
        // cycle -- then read every entry back. ---
        for (int i = 0; i < DEPTH; i++)
            write_word(i[ADDR_WIDTH-1:0], psum_pattern(i));

        for (int i = 0; i < DEPTH; i++) begin
            re    <= 1'b1;
            raddr <= i[ADDR_WIDTH-1:0];
            @(posedge clk);
            #1;   // settle past this edge's rdata <= mem[raddr] update --
                  // reading rdata immediately would race the DUT's always_ff
            re <= 1'b0;
            check_val(rdata, psum_pattern(i), $sformatf("read back mem[%0d]", i));
        end

        // --- Test 2: re=0 holds rdata steady even if raddr changes. ---
        re    <= 1'b1;
        raddr <= 4'd5;
        @(posedge clk);
        #1;
        re <= 1'b0;
        check_val(rdata, psum_pattern(5), "rdata == mem[5] before holding");
        raddr <= 4'd9;          // changing raddr with re=0 must not affect rdata
        @(posedge clk);
        @(posedge clk);
        check_val(rdata, psum_pattern(5), "rdata holds steady while re == 0");

        // --- Test 3: overwrite mem[5] (e.g. a re-run of the same tile),
        // confirm the new value reads back, not the stale one from Test 1. ---
        write_word(4'd5, -32'sd999999);
        re    <= 1'b1;
        raddr <= 4'd5;
        @(posedge clk);
        #1;
        re <= 1'b0;
        check_val(rdata, -32'sd999999, "read reflects overwrite, not stale value");

        // --- Test 4: back-to-back pipelined reads -- one rdata per cycle,
        // one cycle behind raddr, with re held high throughout. This is the
        // access pattern the host/DMA side uses to stream a finished tile
        // back to DDR. ---
        re    <= 1'b1;
        raddr <= 4'd0;
        @(posedge clk);
        #1;
        for (int i = 1; i < DEPTH; i++) begin
            // Check the *previous* address's data before advancing raddr.
            // mem[5] is -999999 here, not psum_pattern(5) -- Test 3
            // overwrote it and that change persists.
            check_val(rdata, (i - 1 == 5) ? -32'sd999999 : psum_pattern(i - 1),
                       $sformatf("pipelined read: rdata == mem[%0d] while raddr now == %0d", i - 1, i));
            raddr <= i[ADDR_WIDTH-1:0];
            @(posedge clk);
            #1;
        end
        re <= 1'b0;
        check_val(rdata, psum_pattern(DEPTH - 1), "pipelined read: final rdata == mem[DEPTH-1]");

        // --- Summary ---
        if (errors == 0)
            $display("\n=== ALL %0d CHECKS PASSED ===\n", checks);
        else
            $display("\n=== %0d/%0d CHECKS FAILED ===\n", errors, checks);

        $finish;
    end

endmodule
