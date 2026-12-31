// Post-GEMM output stage (Phase 8): bias add -> ReLU -> requantize.
//
//   biased <- acc_in + bias_in         (INT32, same width as the accumulator)
//   relu   <- biased < 0 ? 0 : biased  (ReLU, done before requantizing --
//                                       clamping in INT32 first avoids the
//                                       wrong answer an 8-bit truncate-then-
//                                       clamp would give on a large negative
//                                       value)
//   data_out <- saturate(relu >>> SHIFT_AMOUNT, INT8 range)
//
// This is a *simplified* requantization: a fixed right-shift, not a real
// per-layer floating-point scale factor (real_value = scale * int_value).
// A true scale multiply would need a hardware multiplier plus rounding
// logic; the shift-based version needs neither, so it's the version this
// project starts with. See docs/project_learning_roadmap.md Phase 8 for
// the reasoning and what upgrading this to a real scale factor would need.
//
// One cycle of latency (registered output), matching the buffers in
// phase5/rtl/ -- this is meant to be a pipeline stage between the systolic
// array's accumulator and the output buffer, not a combinational passthrough.
module bias_relu #(
    parameter int DATA_WIDTH   = 8,    // quantized output width (INT8)
    parameter int ACC_WIDTH    = 32,   // accumulator/bias width (INT32)
    parameter int SHIFT_AMOUNT = 8     // right-shift applied during requantization
) (
    input  logic clk,
    input  logic rst_n,   // async active-low reset: forces valid_out/data_out to 0 immediately

    input  logic                        valid_in,
    input  logic signed [ACC_WIDTH-1:0] acc_in,    // raw GEMM accumulator (psum)
    input  logic signed [ACC_WIDTH-1:0] bias_in,   // bias for this output element

    output logic                          valid_out,
    output logic signed [DATA_WIDTH-1:0]  data_out  // quantized INT8 activation
);

    localparam signed [ACC_WIDTH-1:0] QMAX = (1 <<< (DATA_WIDTH - 1)) - 1;  // 127

    logic signed [ACC_WIDTH-1:0] biased;
    logic signed [ACC_WIDTH-1:0] relu_out;
    logic signed [ACC_WIDTH-1:0] shifted;
    logic signed [ACC_WIDTH-1:0] saturated;

    always_comb begin
        biased   = acc_in + bias_in;
        // ReLU: clamp negative values to 0 in full accumulator precision,
        // before the shift below throws away the low bits.
        relu_out = biased[ACC_WIDTH-1] ? '0 : biased;
        // Arithmetic right shift -- relu_out is always >= 0 here, so this
        // is equivalent to an unsigned shift, but stays signed for the
        // saturation compare below.
        shifted  = relu_out >>> SHIFT_AMOUNT;
        // Only an upper clamp is needed: ReLU already guarantees shifted
        // >= 0, so it can never be below INT8's -128 floor.
        saturated = (shifted > QMAX) ? QMAX : shifted;
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            valid_out <= 1'b0;
            data_out  <= '0;
        end
        else begin
            valid_out <= valid_in;
            data_out  <= saturated[DATA_WIDTH-1:0];
        end
    end

endmodule
