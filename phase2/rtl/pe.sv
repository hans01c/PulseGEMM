// Systolic Processing Element (Phase 2).
//
// Wraps the Phase 1 MAC unit (phase1/rtl/mac.sv) with the two pipeline
// registers a systolic array needs to move operands from one PE to the
// next, one cycle at a time:
//
//   a_out <= a_in
//   b_out <= b_in
//   psum  <= psum + a_in * b_in     (via the MAC, when en)
//
// Dataflow forwarding (a_out/b_out) is unconditional every cycle: it is
// the array's clock-driven "conveyor belt" and must keep moving even on
// a cycle where this PE's own accumulator is idle (en=0) or being reset
// for a new tile (clear=1). Only the local accumulate is gated by en/clear
// -- that separation is what lets a `clear` between tiles restart this
// PE's psum without stalling the operands already in flight to its
// downstream neighbors.
module pe #(
    parameter int DATA_WIDTH = 8,   // operand width (INT8)
    parameter int ACC_WIDTH  = 32   // accumulator width (INT32)
) (
    input  logic clk,
    input  logic rst_n,   // async active-low reset: forces psum/a_out/b_out to 0 immediately
    input  logic en,      // accumulate a_in*b_in into psum on this clock edge
    input  logic clear,   // synchronous: zero psum on this clock edge (does not affect a_out/b_out)

    input  logic signed [DATA_WIDTH-1:0] a_in,
    input  logic signed [DATA_WIDTH-1:0] b_in,

    output logic signed [DATA_WIDTH-1:0] a_out,
    output logic signed [DATA_WIDTH-1:0] b_out,
    output logic signed [ACC_WIDTH-1:0]  psum
);

    mac #(
        .DATA_WIDTH (DATA_WIDTH),
        .ACC_WIDTH  (ACC_WIDTH)
    ) mac_inst (
        .clk   (clk),
        .rst_n (rst_n),
        .en    (en),
        .clear (clear),
        .a     (a_in),
        .b     (b_in),
        .psum  (psum)
    );

    // Pipeline registers: forward operands to the next PE one cycle later,
    // regardless of en/clear, so the array-wide dataflow never stalls.
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            a_out <= '0;
            b_out <= '0;
        end
        else begin
            a_out <= a_in;
            b_out <= b_in;
        end
    end

endmodule
