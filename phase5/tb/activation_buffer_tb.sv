// Self-checking testbench for the activation buffer (phase5/rtl/activation_buffer.sv).
//
// Covers the Phase 5 completion criteria for this module:
//   - a write followed by a read (one cycle later) returns the written value
//   - re=0 holds rdata steady -- no read happens without it
//   - overwriting an address is reflected on the next read, not the stale value
//   - back-to-back reads pipeline correctly: driving a new raddr every cycle
//     with re held high yields one rdata per cycle, one cycle behind raddr --
//     this is the exact streaming pattern a Phase 5 feed controller relies on
//     to replace phase4/tb/systolic_array_tb.sv's testbench-driven a_in feed.
`timescale 1ns/1ps

module activation_buffer_tb;

    localparam int  DATA_WIDTH = 8;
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

    activation_buffer #(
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

    initial begin
        // --- Init: hold everything idle for one cycle before use. ---
        we    = 1'b0;
        re    = 1'b0;
        waddr = '0;
        wdata = '0;
        raddr = '0;
        @(posedge clk);

        // --- Test 1: fill every address with addr*3 - 8 (spans negative,
        // zero, and positive INT8 values), then read each one back. ---
        for (int i = 0; i < DEPTH; i++)
            write_word(i[ADDR_WIDTH-1:0], (i * 3) - 8);

        for (int i = 0; i < DEPTH; i++) begin
            re    <= 1'b1;
            raddr <= i[ADDR_WIDTH-1:0];
            @(posedge clk);
            // Settle past this edge's rdata <= mem[raddr] update -- reading
            // rdata immediately would race the DUT's own always_ff.
            #1;
            re <= 1'b0;
            check_val(rdata, (i * 3) - 8, $sformatf("read back mem[%0d]", i));
        end

        // --- Test 2: re=0 holds rdata steady even if raddr changes. ---
        re    <= 1'b1;
        raddr <= 4'd5;
        @(posedge clk);
        #1;   // see the note in Test 1 -- same same-edge NBA race
        re <= 1'b0;
        check_val(rdata, (5 * 3) - 8, "rdata == mem[5] before holding");
        raddr <= 4'd9;          // changing raddr with re=0 must not affect rdata
        @(posedge clk);
        @(posedge clk);
        check_val(rdata, (5 * 3) - 8, "rdata holds steady while re == 0");

        // --- Test 3: overwrite mem[5], confirm the new value reads back,
        // not the stale one from Test 1. ---
        write_word(4'd5, -8'sd42);
        re    <= 1'b1;
        raddr <= 4'd5;
        @(posedge clk);
        #1;   // see the note in Test 1 -- same same-edge NBA race
        re <= 1'b0;
        check_val(rdata, -8'sd42, "read reflects overwrite, not stale value");

        // --- Test 4: back-to-back pipelined reads -- one rdata per cycle,
        // one cycle behind raddr, with re held high throughout. This is the
        // exact access pattern a Phase 5 feed controller will use to stream
        // a row into the systolic array one operand per cycle. ---
        re    <= 1'b1;
        raddr <= 4'd0;
        @(posedge clk);
        #1;   // see the note in Test 1 -- same same-edge NBA race
        for (int i = 1; i < DEPTH; i++) begin
            // Check the *previous* address's data before advancing raddr:
            // mem[i-1]'s value became visible on the edge just settled above
            // (or the previous loop iteration's edge), one cycle before the
            // edge that will make mem[i] visible. mem[5] is -42 here, not
            // (5*3)-8 == 7 -- Test 3 overwrote it and that change persists.
            check_val(rdata, (i - 1 == 5) ? -8'sd42 : ((i - 1) * 3) - 8,
                       $sformatf("pipelined read: rdata == mem[%0d] while raddr now == %0d", i - 1, i));
            raddr <= i[ADDR_WIDTH-1:0];
            @(posedge clk);
            #1;   // see the note in Test 1 -- same same-edge NBA race
        end
        re <= 1'b0;
        check_val(rdata, ((DEPTH - 1) * 3) - 8, "pipelined read: final rdata == mem[DEPTH-1]");

        // --- Summary ---
        if (errors == 0)
            $display("\n=== ALL %0d CHECKS PASSED ===\n", checks);
        else
            $display("\n=== %0d/%0d CHECKS FAILED ===\n", errors, checks);

        $finish;
    end

endmodule
