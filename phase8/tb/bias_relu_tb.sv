// Self-checking testbench for the bias/ReLU/requantize stage
// (phase8/rtl/bias_relu.sv).
//
// Covers: plain positive pass-through, bias pulling a negative accumulator
// positive, ReLU clamping a value bias can't rescue, saturation at the
// INT8 ceiling (both just-under and just-over the boundary), the
// valid_in/valid_out pipeline relationship, and back-to-back streamed
// inputs (the access pattern a real drain sequence would use).
`timescale 1ns/1ps

module bias_relu_tb;

    localparam int  DATA_WIDTH   = 8;
    localparam int  ACC_WIDTH    = 32;
    localparam int  SHIFT_AMOUNT = 8;
    localparam time CLK_PERIOD   = 10ns;

    logic clk;
    logic rst_n;
    logic valid_in;
    logic signed [ACC_WIDTH-1:0] acc_in;
    logic signed [ACC_WIDTH-1:0] bias_in;
    logic valid_out;
    logic signed [DATA_WIDTH-1:0] data_out;

    int errors = 0;
    int checks = 0;

    bias_relu #(
        .DATA_WIDTH   (DATA_WIDTH),
        .ACC_WIDTH    (ACC_WIDTH),
        .SHIFT_AMOUNT (SHIFT_AMOUNT)
    ) dut (
        .clk       (clk),
        .rst_n     (rst_n),
        .valid_in  (valid_in),
        .acc_in    (acc_in),
        .bias_in   (bias_in),
        .valid_out (valid_out),
        .data_out  (data_out)
    );

    // 100 MHz clock.
    initial clk = 1'b0;
    always #(CLK_PERIOD/2) clk = ~clk;

    // Behavioral reference model -- mirrors the DUT's combinational logic
    // exactly (bias add -> ReLU in full precision -> shift -> upper-clamp).
    function automatic int signed expected_out(input int signed acc, input int signed bias);
        int signed biased;
        int signed relu;
        int signed shifted;
        biased  = acc + bias;
        relu    = (biased < 0) ? 0 : biased;
        shifted = relu >>> SHIFT_AMOUNT;
        return (shifted > 127) ? 127 : shifted;
    endfunction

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

    // Drive one (acc, bias) pair for a cycle, then check the registered
    // output the cycle after -- #1 settles past this edge's always_ff
    // update before reading, same as every other testbench in this
    // project (see phase5's buffers for why: reading right after
    // @(posedge clk) races the DUT's own non-blocking assignment).
    task automatic apply_and_check(input logic signed [ACC_WIDTH-1:0] acc,
                                    input logic signed [ACC_WIDTH-1:0] bias,
                                    input string name);
        valid_in <= 1'b1;
        acc_in   <= acc;
        bias_in  <= bias;
        @(posedge clk);
        #1;
        check_val(data_out, expected_out(acc, bias), name);
        checks++;
        if (valid_out !== 1'b1) begin
            errors++;
            $error("[FAIL] %s: valid_out expected 1, got %0d", name, valid_out);
        end else begin
            $display("[PASS] %s: valid_out == 1", name);
        end
    endtask

    initial begin
        // --- Reset ---
        rst_n    = 1'b0;
        valid_in = 1'b0;
        acc_in   = '0;
        bias_in  = '0;
        @(posedge clk);
        #1;
        checks++;
        if (valid_out !== 1'b0 || data_out !== 8'sd0) begin
            errors++;
            $error("[FAIL] reset: expected valid_out=0, data_out=0, got valid_out=%0d data_out=%0d",
                    valid_out, data_out);
        end else begin
            $display("[PASS] reset: valid_out=0, data_out=0");
        end
        rst_n = 1'b1;
        @(posedge clk);

        // --- Test 1: plain positive value, no bias. 5000 >>> 8 = 19. ---
        apply_and_check(32'sd5000, 32'sd0, "positive, no bias");

        // --- Test 2: bias pulls a negative accumulator positive.
        // -1000 + 2000 = 1000; 1000 >>> 8 = 3. ---
        apply_and_check(-32'sd1000, 32'sd2000, "bias rescues negative accumulator");

        // --- Test 3: bias isn't enough -- ReLU clamps to 0.
        // -5000 + 100 = -4900, still negative. ---
        apply_and_check(-32'sd5000, 32'sd100, "ReLU clamps when bias isn't enough");

        // --- Test 4: exactly at the INT8 ceiling after shift.
        // 127 << 8 = 32512; 32512 >>> 8 = 127 (no saturation triggered). ---
        apply_and_check(32'sd32512, 32'sd0, "just at INT8 ceiling (127), no saturation");

        // --- Test 5: one shifted-unit past the ceiling -- must saturate to 127.
        // 128 << 8 = 32768; 32768 >>> 8 = 128, saturates to 127. ---
        apply_and_check(32'sd32768, 32'sd0, "just past INT8 ceiling, saturates to 127");

        // --- Test 6: large accumulator + large bias, well past saturation. ---
        apply_and_check(32'sd1_000_000, 32'sd500_000, "far past ceiling, saturates to 127");

        // --- Test 7: valid_in low -> valid_out low one cycle later,
        // regardless of what acc_in/bias_in happen to be. ---
        valid_in <= 1'b0;
        acc_in   <= 32'sd12345;
        bias_in  <= 32'sd0;
        @(posedge clk);
        #1;
        checks++;
        if (valid_out !== 1'b0) begin
            errors++;
            $error("[FAIL] valid_in=0: expected valid_out=0, got %0d", valid_out);
        end else begin
            $display("[PASS] valid_in=0: valid_out=0");
        end

        // --- Test 8: back-to-back streamed inputs, one per cycle -- the
        // pattern a real drain sequence (feed_controller's DRAIN state,
        // once this is wired in) would use. Check each registered output
        // one cycle behind its input, while a new input is already being
        // applied on top of it. ---
        begin
            static int signed accs  [0:3] = '{100, -50, 40000, 200};
            static int signed biases[0:3] = '{0,   200,  0,     -50};

            valid_in <= 1'b1;
            acc_in   <= accs[0];
            bias_in  <= biases[0];
            @(posedge clk);
            #1;
            for (int i = 1; i < 4; i++) begin
                check_val(data_out, expected_out(accs[i-1], biases[i-1]),
                          $sformatf("streamed[%0d]", i - 1));
                acc_in  <= accs[i];
                bias_in <= biases[i];
                @(posedge clk);
                #1;
            end
            check_val(data_out, expected_out(accs[3], biases[3]), "streamed[3]");
            valid_in <= 1'b0;
        end

        // --- Summary ---
        if (errors == 0)
            $display("\n=== ALL %0d CHECKS PASSED ===\n", checks);
        else
            $display("\n=== %0d/%0d CHECKS FAILED ===\n", errors, checks);

        $finish;
    end

endmodule
