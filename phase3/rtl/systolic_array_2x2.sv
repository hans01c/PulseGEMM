// 2x2 INT8 systolic matrix multiplier (Phase 3).
//
//            b_in0   b_in1
//              |       |
//              v       v
//  a_in0 -> [pe00] -> [pe01] ->(a0 drain)
//              |       |
//              v       v
//  a_in1 -> [pe10] -> [pe11] ->(a1 drain)
//              |       |
//              v       v
//           (b0 drain)  (b1 drain)
//
// Four phase2/rtl/pe.sv instances wired by hand: pe[i][j]'s a_in comes
// from pe[i][j-1]'s a_out (or the array's left edge when j=0), and its
// b_in comes from pe[i-1][j]'s b_out (or the array's top edge when i=0).
// Output-stationary: psum stays resident in each PE and never moves;
// only A (left-to-right) and B (top-to-bottom) move, one hop per cycle.
//
// This module does NOT skew its inputs -- it is pure wiring. Correctness
// depends on the *caller* feeding a_in0/a_in1 and b_in0/b_in1 with the
// right per-row/per-column cycle offsets (see phase3/tb/systolic_array_2x2_tb.sv
// for why an un-skewed feed produces wrong results on the off-diagonal PEs).
module systolic_array_2x2 #(
    parameter int DATA_WIDTH = 8,   // operand width (INT8)
    parameter int ACC_WIDTH  = 32   // accumulator width (INT32)
) (
    input  logic clk,
    input  logic rst_n,
    input  logic en,
    input  logic clear,

    // Left edge: one A operand per row, per cycle.
    input  logic signed [DATA_WIDTH-1:0] a_in0,   // row 0
    input  logic signed [DATA_WIDTH-1:0] a_in1,   // row 1

    // Top edge: one B operand per column, per cycle.
    input  logic signed [DATA_WIDTH-1:0] b_in0,   // col 0
    input  logic signed [DATA_WIDTH-1:0] b_in1,   // col 1

    // Output-stationary partial sums: psum_ij == C[i][j].
    output logic signed [ACC_WIDTH-1:0] psum00,
    output logic signed [ACC_WIDTH-1:0] psum01,
    output logic signed [ACC_WIDTH-1:0] psum10,
    output logic signed [ACC_WIDTH-1:0] psum11
);

    // PE-to-PE links, named a_<dest row><dest col> / b_<dest row><dest col>
    // for the PE that consumes them as its a_in/b_in.
    logic signed [DATA_WIDTH-1:0] a_01, a_11;   // horizontal hop: col0 -> col1
    logic signed [DATA_WIDTH-1:0] b_10, b_11;   // vertical hop:   row0 -> row1

    // Right/bottom edges drain off the array; a 4x4 array (Phase 4) would
    // chain these into the next tile of PEs instead of leaving them unused.
    logic signed [DATA_WIDTH-1:0] a_drain_row0, a_drain_row1;
    logic signed [DATA_WIDTH-1:0] b_drain_col0, b_drain_col1;

    pe #(.DATA_WIDTH(DATA_WIDTH), .ACC_WIDTH(ACC_WIDTH)) pe00 (
        .clk   (clk),
        .rst_n (rst_n),
        .en    (en),
        .clear (clear),
        .a_in  (a_in0),
        .b_in  (b_in0),
        .a_out (a_01),
        .b_out (b_10),
        .psum  (psum00)
    );

    pe #(.DATA_WIDTH(DATA_WIDTH), .ACC_WIDTH(ACC_WIDTH)) pe01 (
        .clk   (clk),
        .rst_n (rst_n),
        .en    (en),
        .clear (clear),
        .a_in  (a_01),
        .b_in  (b_in1),
        .a_out (a_drain_row0),
        .b_out (b_11),
        .psum  (psum01)
    );

    pe #(.DATA_WIDTH(DATA_WIDTH), .ACC_WIDTH(ACC_WIDTH)) pe10 (
        .clk   (clk),
        .rst_n (rst_n),
        .en    (en),
        .clear (clear),
        .a_in  (a_in1),
        .b_in  (b_10),
        .a_out (a_11),
        .b_out (b_drain_col0),
        .psum  (psum10)
    );

    pe #(.DATA_WIDTH(DATA_WIDTH), .ACC_WIDTH(ACC_WIDTH)) pe11 (
        .clk   (clk),
        .rst_n (rst_n),
        .en    (en),
        .clear (clear),
        .a_in  (a_11),
        .b_in  (b_11),
        .a_out (a_drain_row1),
        .b_out (b_drain_col1),
        .psum  (psum11)
    );

endmodule
