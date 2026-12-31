// On-chip activation buffer (Phase 5): simple dual-port BRAM, meant to be
// inferred as a Cyclone V M10K block rather than built from logic/registers.
//
// One port only writes (host/DMA side fills the buffer with the next tile's
// activations), the other port only reads (the feed controller streams rows
// into systolic_array.sv's a_in, replacing what phase4/tb/systolic_array_tb.sv
// currently does by driving a_in directly from a testbench task).
//
// Two rules that keep this mapped onto a real M10K block instead of falling
// back to logic-based memory during synthesis:
//   1. No reset on the memory array or the read-data register. M10K's
//      inference template does not support async clear on its output
//      register; adding rst_n here would force Quartus to build this out of
//      regular flip-flops/LUTs instead.
//   2. The read path is registered (`rdata <= mem[raddr]`), not combinational
//      (`assign rdata = mem[raddr]`). M10K is synchronous-read hardware: the
//      output register *is* the one cycle of read latency, not an optional
//      extra pipeline stage.
//
// Consequence for callers: rdata reflects the raddr/re that were presented
// on the *previous* clock edge, not the current one. A consumer that wants
// mem[5] must hold raddr==5 with re==1 for one cycle, then sample rdata one
// cycle later.
//
// Writing and reading the same address on the same cycle is not used by this
// design and is left undefined -- avoid relying on that overlap.
module activation_buffer #(
    parameter int DATA_WIDTH = 8,                  // INT8 activations
    parameter int DEPTH      = 256,                // entries the buffer holds
    parameter int ADDR_WIDTH = $clog2(DEPTH)
) (
    input logic clk,

    // Write port -- fills the buffer (host/testbench today, DMA in Phase 7+).
    input logic                          we,
    input logic [ADDR_WIDTH-1:0]         waddr,
    input logic signed [DATA_WIDTH-1:0]  wdata,

    // Read port -- feeds the systolic array. One cycle of latency: see the
    // module header above.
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
