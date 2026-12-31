// On-chip output buffer (Phase 5): same simple dual-port BRAM pattern as
// activation_buffer.sv/weight_buffer.sv (no reset, registered read -- see
// activation_buffer.sv's header for why), but with the roles reversed:
//
//                activation_buffer / weight_buffer      output_buffer
//   written by:  host / DMA (before compute starts)      systolic array / gemm_controller (after compute finishes)
//   read by:     systolic array (streams into a_in/b_in) host / DMA (reads the finished tile back)
//   data width:  DATA_WIDTH (INT8 operands)               ACC_WIDTH (INT32 accumulator results)
//
// The write side is the one that actually differs in *usage*, not
// structure: a_in/b_in feed the array one operand per cycle over many
// cycles, but psum[i][j] all become valid together, at the end of one
// tile pass (see phase4/rtl/systolic_array.sv's psum output). Something
// upstream of this module -- the Phase 5 feed controller, not yet written
// -- has to walk psum[0], psum[1], ... psum[N*N-1] one at a time and drive
// we/waddr/wdata for each, because a single BRAM write port can only take
// one address per cycle; it cannot capture an N*N-wide parallel bus in one
// shot. This module only stores what it's given -- the serialization is
// the controller's job, not this buffer's.
module output_buffer #(
    parameter int DATA_WIDTH = 32,                 // INT32 accumulator results
    parameter int DEPTH      = 256,                // entries the buffer holds
    parameter int ADDR_WIDTH = $clog2(DEPTH)
) (
    input logic clk,

    // Write port -- captures one psum[k] per cycle (gemm_controller's DRAIN
    // state, once written; a testbench stands in for it today).
    input logic                          we,
    input logic [ADDR_WIDTH-1:0]         waddr,
    input logic signed [DATA_WIDTH-1:0]  wdata,

    // Read port -- the host/DMA side, reading the finished tile back out.
    // One cycle of latency: rdata reflects the raddr/re presented on the
    // previous edge.
    input  logic                          re,
    input  logic [ADDR_WIDTH-1:0]         raddr,
    output logic signed [DATA_WIDTH-1:0]  rdata
);

    logic signed [DATA_WIDTH-1:0] mem [DEPTH];

    always_ff @(posedge clk) begin
        if (we)
            mem[waddr] <= wdata;
    end

    always_ff @(posedge clk) begin
        if (re)
            rdata <= mem[raddr];
    end

endmodule
