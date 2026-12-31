// Parameterized NxN INT8 systolic GEMM engine (Phase 4).
//
// Same wiring pattern as phase3/rtl/systolic_array_2x2.sv -- pe[i][j]'s
// a_in comes from pe[i][j-1].a_out (or the left edge a_in[i] when j==0),
// and its b_in comes from pe[i-1][j].b_out (or the top edge b_in[j] when
// i==0) -- but generated with a `generate` loop instead of hand-wiring
// four instances, so N is a build-time parameter (default 4, per roadmap).
//
// Like Phase 3, this module is pure wiring: it does not skew its inputs.
// The caller (see phase4/tb/systolic_array_tb.sv) is responsible for
// feeding row i's A sequence i cycles late and column j's B sequence j
// cycles late so that pe[i][j] multiplies matching (i,k)/(k,j) pairs.
module systolic_array #(
    parameter int N          = 4,   // array is N x N PEs
    parameter int DATA_WIDTH = 8,   // operand width (INT8)
    parameter int ACC_WIDTH  = 32   // accumulator width (INT32)
) (
    input  logic clk,
    input  logic rst_n,
    input  logic en,
    input  logic clear,

    // Left edge: one A operand per row, per cycle.
    input  logic signed [DATA_WIDTH-1:0] a_in [N],

    // Top edge: one B operand per column, per cycle.
    input  logic signed [DATA_WIDTH-1:0] b_in [N],

    // Output-stationary partial sums, row-major: psum[i*N+j] == C[i][j].
    output logic signed [ACC_WIDTH-1:0]  psum [N*N]
);

    // PE-to-PE links. a_link[row][col] is the a_in seen by pe[row][col];
    // a_link[row][N] is the drain off the right edge (unused here, but is
    // exactly the port a Phase 6 tiling controller would chain into the
    // next tile). b_link is the same idea, transposed, for the vertical hops.
    logic signed [DATA_WIDTH-1:0] a_link [N][N+1];
    logic signed [DATA_WIDTH-1:0] b_link [N+1][N];

    genvar row, col;
    generate
        for (row = 0; row < N; row++) begin : g_row
            for (col = 0; col < N; col++) begin : g_col

                // Left/top edges feed in from the array's ports; every
                // other link is driven by the neighboring PE's a_out/b_out.
                if (col == 0) begin : g_a_edge
                    assign a_link[row][0] = a_in[row];
                end
                if (row == 0) begin : g_b_edge
                    assign b_link[0][col] = b_in[col];
                end

                pe #(
                    .DATA_WIDTH (DATA_WIDTH),
                    .ACC_WIDTH  (ACC_WIDTH)
                ) pe_inst (
                    .clk   (clk),
                    .rst_n (rst_n),
                    .en    (en),
                    .clear (clear),
                    .a_in  (a_link[row][col]),
                    .b_in  (b_link[row][col]),
                    .a_out (a_link[row][col+1]),
                    .b_out (b_link[row+1][col]),
                    .psum  (psum[row*N+col])
                );

            end
        end
    endgenerate

endmodule
