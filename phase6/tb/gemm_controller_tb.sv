// Self-checking testbench for the GEMM controller (phase6/rtl/gemm_controller.sv).
//
// Computes a full 8x8x8 GEMM (M_TILES=N_TILES=K_TILES=2, N=4 -- twice the
// physical array's size in every dimension) by acting as the "host": react
// to load_req by writing the requested tile's A row-slice/B column-slice
// into the row/col buffers, and react to tile_done by reading that output
// tile's N*N results back out. Compared element-by-element against a
// plain triple-loop reference model over the *full* 8x8x8 problem -- same
// verification methodology as phase4/tb/systolic_array_tb.sv, just over a
// bigger matrix that no longer fits the physical array in one pass.
`timescale 1ns/1ps

module gemm_controller_tb;

    localparam int  N          = 4;
    localparam int  DATA_WIDTH = 8;
    localparam int  ACC_WIDTH  = 32;
    localparam int  M_TILES    = 2;
    localparam int  N_TILES    = 2;
    localparam int  K_TILES    = 2;
    localparam int  M_FULL     = M_TILES * N;   // 8
    localparam int  N_FULL     = N_TILES * N;   // 8
    localparam int  K_FULL     = K_TILES * N;   // 8
    localparam int  ADDR_W_ROW = $clog2(N);
    localparam int  ADDR_W_OUT = $clog2(N*N);
    localparam int  MT_WIDTH   = $clog2(M_TILES);
    localparam int  NT_WIDTH   = $clog2(N_TILES);
    localparam int  KT_WIDTH   = $clog2(K_TILES);
    localparam time CLK_PERIOD = 10ns;

    logic clk;
    logic rst_n;
    logic start;
    logic done;

    logic                       load_req;
    logic [MT_WIDTH-1:0]        m_tile;
    logic [NT_WIDTH-1:0]        n_tile;
    logic [KT_WIDTH-1:0]        k_tile;
    logic                       load_done;

    logic                         a_we    [N];
    logic [ADDR_W_ROW-1:0]        a_waddr [N];
    logic signed [DATA_WIDTH-1:0] a_wdata [N];
    logic                         b_we    [N];
    logic [ADDR_W_ROW-1:0]        b_waddr [N];
    logic signed [DATA_WIDTH-1:0] b_wdata [N];

    logic                       tile_done;
    logic                       tile_ack;
    logic                          out_re;
    logic [ADDR_W_OUT-1:0]         out_raddr;
    logic signed [ACC_WIDTH-1:0]   out_rdata;

    int errors = 0;
    int checks = 0;

    gemm_controller #(
        .N          (N),
        .DATA_WIDTH (DATA_WIDTH),
        .ACC_WIDTH  (ACC_WIDTH),
        .M_TILES    (M_TILES),
        .N_TILES    (N_TILES),
        .K_TILES    (K_TILES)
    ) dut (
        .clk        (clk),
        .rst_n      (rst_n),
        .start      (start),
        .done       (done),
        .load_req   (load_req),
        .m_tile     (m_tile),
        .n_tile     (n_tile),
        .k_tile     (k_tile),
        .load_done  (load_done),
        .a_we       (a_we),
        .a_waddr    (a_waddr),
        .a_wdata    (a_wdata),
        .b_we       (b_we),
        .b_waddr    (b_waddr),
        .b_wdata    (b_wdata),
        .tile_done  (tile_done),
        .tile_ack   (tile_ack),
        .out_re     (out_re),
        .out_raddr  (out_raddr),
        .out_rdata  (out_rdata)
    );

    // 100 MHz clock.
    initial clk = 1'b0;
    always #(CLK_PERIOD/2) clk = ~clk;

    logic signed [DATA_WIDTH-1:0] mat_a  [M_FULL][K_FULL];
    logic signed [DATA_WIDTH-1:0] mat_b  [K_FULL][N_FULL];
    logic signed [ACC_WIDTH-1:0]  expected [M_FULL][N_FULL];
    logic signed [ACC_WIDTH-1:0]  result   [M_FULL][N_FULL];

    task automatic check_val(input logic signed [ACC_WIDTH-1:0] actual,
                              input logic signed [ACC_WIDTH-1:0] expected_val,
                              input string name);
        checks++;
        if (actual !== expected_val) begin
            errors++;
            $error("[FAIL] %s: got %0d, expected %0d", name, actual, expected_val);
        end else begin
            $display("[PASS] %s: got %0d", name, actual);
        end
    endtask

    // Writes this k-tile's A row-slice (rows mt*N..+N, cols kt*N..+N) and
    // B column-slice (rows kt*N..+N, cols nt*N..+N) into the row/col
    // buffers, N elements each, then pulses load_done -- same load
    // pattern as feed_controller_tb.sv's load_buffers(), just addressed
    // into a sub-tile of the full matrices instead of the whole thing.
    task automatic load_tile(input int mt, input int nt, input int kt);
        for (int k = 0; k < N; k++) begin
            for (int i = 0; i < N; i++) begin
                a_we[i]    <= 1'b1;
                a_waddr[i] <= k[ADDR_W_ROW-1:0];
                a_wdata[i] <= mat_a[mt*N + i][kt*N + k];
                b_we[i]    <= 1'b1;
                b_waddr[i] <= k[ADDR_W_ROW-1:0];
                b_wdata[i] <= mat_b[kt*N + k][nt*N + i];
            end
            @(posedge clk);
        end
        for (int i = 0; i < N; i++) begin
            a_we[i] <= 1'b0;
            b_we[i] <= 1'b0;
        end
        load_done <= 1'b1;
        @(posedge clk);
        load_done <= 1'b0;
    endtask

    // Reads this finished output tile's N*N results into result[][] at
    // (mt, nt)'s position in the full output matrix, then pulses tile_ack.
    task automatic read_tile(input int mt, input int nt);
        for (int i = 0; i < N; i++) begin
            for (int j = 0; j < N; j++) begin
                out_re    <= 1'b1;
                out_raddr <= ADDR_W_OUT'(i * N + j);
                @(posedge clk);
                #1;   // settle past this edge's rdata <= mem[raddr] update --
                      // same same-edge NBA lesson as every buffer testbench.
                result[mt*N + i][nt*N + j] = out_rdata;
            end
        end
        out_re   <= 1'b0;
        tile_ack <= 1'b1;
        @(posedge clk);
        tile_ack <= 1'b0;
    endtask

    int seed;

    initial begin
        // --- Reset ---
        rst_n     = 1'b0;
        start     = 1'b0;
        load_done = 1'b0;
        tile_ack  = 1'b0;
        out_re    = 1'b0;
        out_raddr = '0;
        for (int i = 0; i < N; i++) begin
            a_we[i] = 1'b0; a_waddr[i] = '0; a_wdata[i] = '0;
            b_we[i] = 1'b0; b_waddr[i] = '0; b_wdata[i] = '0;
        end
        repeat (2) @(posedge clk);
        rst_n = 1'b1;
        @(posedge clk);

        // --- Build an 8x8x8 problem and its reference result ---
        seed = 32'hFEEDBEE;
        for (int i = 0; i < M_FULL; i++)
            for (int k = 0; k < K_FULL; k++)
                mat_a[i][k] = $random(seed);
        for (int k = 0; k < K_FULL; k++)
            for (int j = 0; j < N_FULL; j++)
                mat_b[k][j] = $random(seed);

        for (int i = 0; i < M_FULL; i++) begin
            for (int j = 0; j < N_FULL; j++) begin
                expected[i][j] = '0;
                for (int k = 0; k < K_FULL; k++)
                    expected[i][j] += mat_a[i][k] * mat_b[k][j];
            end
        end

        // --- Run the whole tiled GEMM, acting as the host for every
        // load_req/tile_done the controller raises ---
        start <= 1'b1;
        @(posedge clk);
        #1;   // settle past this edge's DUT state update before polling
        start <= 1'b0;

        forever begin
            if (done)
                break;
            if (load_req)
                load_tile(int'(m_tile), int'(n_tile), int'(k_tile));
            if (tile_done)
                read_tile(int'(m_tile), int'(n_tile));
            @(posedge clk);
            #1;   // settle past this edge before re-checking load_req/tile_done/done
        end

        checks++;
        if (!done) begin
            errors++;
            $error("[FAIL] whole GEMM: done never asserted");
        end else begin
            $display("[PASS] whole GEMM: done asserted");
        end

        for (int i = 0; i < M_FULL; i++)
            for (int j = 0; j < N_FULL; j++)
                check_val(result[i][j], expected[i][j], $sformatf("C[%0d][%0d]", i, j));

        // --- Summary ---
        if (errors == 0)
            $display("\n=== ALL %0d CHECKS PASSED ===\n", checks);
        else
            $display("\n=== %0d/%0d CHECKS FAILED ===\n", errors, checks);

        $finish;
    end

endmodule
