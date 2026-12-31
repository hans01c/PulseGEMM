// Self-checking testbench for the parameterized NxN systolic array
// (phase4/rtl/systolic_array.sv), instantiated at the roadmap's N=4.
//
// Verification methodology (roadmap Phase 4): build a reference model in
// the testbench --
//
//   for (i = 0; i < N; i++)
//     for (j = 0; j < N; j++)
//       for (k = 0; k < N; k++)
//         expected[i][j] += A[i][k] * B[k][j];
//
// -- and compare it against the hardware result for every element, for
// both a deterministic case (A x I = A) and randomized matrices, instead
// of hand-computing expected values per test like phase3's testbench did.
//
// The skewed feed schedule is the same idea as Phase 3, just generalized
// to any N: row i's A sequence starts i cycles late, column j's B
// sequence starts j cycles late, so pe[i][j] always multiplies matching
// (i,k)/(k,j) pairs. See run_gemm() below.
`timescale 1ns/1ps

module systolic_array_tb;

    localparam int  N          = 4;
    localparam int  DATA_WIDTH = 8;
    localparam int  ACC_WIDTH  = 32;
    localparam time CLK_PERIOD = 10ns;

    logic clk;
    logic rst_n;
    logic en;
    logic clear;
    logic signed [DATA_WIDTH-1:0] a_in [N];
    logic signed [DATA_WIDTH-1:0] b_in [N];
    logic signed [ACC_WIDTH-1:0]  psum [N*N];

    int errors = 0;
    int checks = 0;

    systolic_array #(
        .N          (N),
        .DATA_WIDTH (DATA_WIDTH),
        .ACC_WIDTH  (ACC_WIDTH)
    ) dut (
        .clk   (clk),
        .rst_n (rst_n),
        .en    (en),
        .clear (clear),
        .a_in  (a_in),
        .b_in  (b_in),
        .psum  (psum)
    );

    // 100 MHz clock.
    initial clk = 1'b0;
    always #(CLK_PERIOD/2) clk = ~clk;

    task automatic check_eq(input logic signed [ACC_WIDTH-1:0] actual,
                             input logic signed [ACC_WIDTH-1:0] expected,
                             input string name);
        checks++;
        if (actual !== expected) begin
            errors++;
            $error("[FAIL] %s: got %0d, expected %0d", name, actual, expected);
        end else begin
            $display("[PASS] %s: got %0d", name, actual);
        end
    endtask

    // Clear the array's accumulators, then feed mat_a/mat_b through the
    // array skewed (row i / col j starts i/j cycles late), and compare
    // every psum[i][j] against the reference triple-loop GEMM.
    task automatic run_gemm(input logic signed [DATA_WIDTH-1:0] mat_a [N][N],
                             input logic signed [DATA_WIDTH-1:0] mat_b [N][N],
                             input string name);
        logic signed [ACC_WIDTH-1:0] expected [N][N];
        int cycles;
        int k_a, k_b;

        for (int i = 0; i < N; i++) begin
            for (int j = 0; j < N; j++) begin
                expected[i][j] = '0;
                for (int k = 0; k < N; k++)
                    expected[i][j] += mat_a[i][k] * mat_b[k][j];
            end
        end

        clear <= 1'b1;
        @(posedge clk);
        clear <= 1'b0;
        @(posedge clk);

        // Last PE (N-1,N-1) needs operands through k=N-1, arriving at
        // t = (N-1)+(N-1)+(N-1) = 3*(N-1); run one cycle past that so its
        // final product is captured.
        cycles = 3 * (N - 1) + 1;
        for (int t = 0; t < cycles; t++) begin
            for (int i = 0; i < N; i++) begin
                k_a = t - i;
                a_in[i] <= (k_a >= 0 && k_a < N) ? mat_a[i][k_a] : '0;
            end
            for (int j = 0; j < N; j++) begin
                k_b = t - j;
                b_in[j] <= (k_b >= 0 && k_b < N) ? mat_b[k_b][j] : '0;
            end
            en <= 1'b1;
            @(posedge clk);
        end
        // Settle past this last edge's NBA updates before reading psum --
        // otherwise the deepest PE (whose final accumulate lands on this
        // exact edge) races the DUT's own always_ff and reads the stale,
        // one-term-short value. Every other PE finished on an earlier edge
        // and is unaffected.
        #1;
        en <= 1'b0;

        for (int i = 0; i < N; i++)
            for (int j = 0; j < N; j++)
                check_eq(psum[i*N+j], expected[i][j], $sformatf("%s: C[%0d][%0d]", name, i, j));
    endtask

    logic signed [DATA_WIDTH-1:0] identity [N][N];
    logic signed [DATA_WIDTH-1:0] mat_a1   [N][N];
    logic signed [DATA_WIDTH-1:0] mat_a2   [N][N];
    logic signed [DATA_WIDTH-1:0] mat_b2   [N][N];
    logic signed [DATA_WIDTH-1:0] mat_a3   [N][N];
    logic signed [DATA_WIDTH-1:0] mat_b3   [N][N];
    int seed;

    initial begin
        // --- Reset ---
        rst_n = 1'b0;
        en    = 1'b0;
        clear = 1'b0;
        for (int i = 0; i < N; i++) begin
            a_in[i] = '0;
            b_in[i] = '0;
        end
        repeat (2) @(posedge clk);
        rst_n = 1'b1;
        @(posedge clk);
        for (int i = 0; i < N; i++)
            for (int j = 0; j < N; j++)
                check_eq(psum[i*N+j], 32'sd0, $sformatf("reset clears psum[%0d][%0d]", i, j));

        // --- Test 1: A x I = A (roadmap's first verification step) ---
        for (int i = 0; i < N; i++) begin
            for (int j = 0; j < N; j++) begin
                identity[i][j] = (i == j) ? 8'sd1 : 8'sd0;
                mat_a1[i][j]   = i * N + j + 1;   // 1..16, arbitrary and well within INT8
            end
        end
        run_gemm(mat_a1, identity, "A x I = A");

        // --- Test 2 & 3: randomized matrices, reproducible via a fixed seed ---
        seed = 32'hC0FFEE;
        for (int i = 0; i < N; i++)
            for (int j = 0; j < N; j++) begin
                mat_a2[i][j] = $random(seed);
                mat_b2[i][j] = $random(seed);
            end
        run_gemm(mat_a2, mat_b2, "random matrices (seed 1)");

        seed = 32'hBADA55;
        for (int i = 0; i < N; i++)
            for (int j = 0; j < N; j++) begin
                mat_a3[i][j] = $random(seed);
                mat_b3[i][j] = $random(seed);
            end
        run_gemm(mat_a3, mat_b3, "random matrices (seed 2)");

        // --- Summary ---
        if (errors == 0)
            $display("\n=== ALL %0d CHECKS PASSED ===\n", checks);
        else
            $display("\n=== %0d/%0d CHECKS FAILED ===\n", errors, checks);

        $finish;
    end

endmodule
