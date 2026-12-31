// INT8 x INT8 -> INT32 multiply-accumulate unit (Phase 1).
//
//   psum <- psum + a*b        when en
//   psum <- 0                 when clear (or reset)
//
// This is the base compute primitive reused, unchanged, as the
// arithmetic core of each PE in the Phase 2 systolic array.
module mac #(
    parameter int DATA_WIDTH = 8,   // operand width (INT8)
    parameter int ACC_WIDTH  = 32   // accumulator width (INT32)
) (
    input  logic clk,
    input  logic rst_n,   // async active-low reset: forces psum to 0 immediately
    input  logic en,      // accumulate a*b into psum on this clock edge
    input  logic clear,   // synchronous: zero psum on this clock edge

    input  logic signed [DATA_WIDTH-1:0] a,
    input  logic signed [DATA_WIDTH-1:0] b,

    output logic signed [ACC_WIDTH-1:0] psum
);

    // Full-precision product needs 2*DATA_WIDTH bits to avoid truncation.
    // e.g. for INT8, the largest-magnitude product is (-128)*(-128) = 16384,
    // which does not fit in 8 bits but does fit exactly in 16.
    logic signed [DATA_WIDTH*2-1:0] product;

    assign product = a * b;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            psum <= '0;
        end
        else if (clear) begin
            // clear takes priority over en so a caller can start a fresh
            // accumulation (e.g. a new output tile) on the same cycle
            // it requests one, without an extra idle cycle.
            psum <= '0;
        end
        else if (en) begin
            // Non-blocking assignment: psum must update using the value
            // held at the *start* of this clock edge, not a value written
            // earlier in the same always_ff evaluation.
            psum <= psum + product;
        end
        // else (en=0, clear=0): hold current value.
    end

endmodule