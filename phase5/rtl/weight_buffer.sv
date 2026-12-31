// On-chip weight buffer (Phase 5): identical structure to
// phase5/rtl/activation_buffer.sv -- same simple dual-port BRAM pattern,
// same no-reset / registered-read rules for M10K inference (see that
// file's header for why). The only difference is which array port it
// feeds: this buffer's read side streams into systolic_array.sv's top
// edge (b_in, one weight column per cycle) instead of the left edge.
//
// Kept as its own module (not a shared/parameterized instance of
// activation_buffer) because on real hardware these are two independent
// BRAM blocks with independent write ports -- typically fed by separate
// DMA channels once Phase 7's data-plane split lands -- not one resource
// doing double duty.
module weight_buffer #(
    parameter int DATA_WIDTH = 8,                  // INT8 weights
    parameter int DEPTH      = 256,                // entries the buffer holds
    parameter int ADDR_WIDTH = $clog2(DEPTH)
) (
    input logic clk,

    // Write port -- fills the buffer (host/testbench today, DMA in Phase 7+).
    input logic                          we,
    input logic [ADDR_WIDTH-1:0]         waddr,
    input logic signed [DATA_WIDTH-1:0]  wdata,

    // Read port -- feeds the systolic array's b_in (top edge). One cycle of
    // latency: rdata reflects the raddr/re presented on the previous edge.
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
