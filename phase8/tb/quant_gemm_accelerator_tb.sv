// Self-checking testbench for the Avalon-MM wrapper (phase8/rtl/quant_gemm_accelerator.sv).
//
// Same shape as phase7/tb/gemm_accelerator_tb.sv (drives avs_write/avs_read/
// avs_address/avs_writedata, samples avs_readdata, the same 8x8x8 tiled
// GEMM), extended with: loading BIAS_DATA once before CONTROL.start, the
// bias-add/ReLU/requantize reference model from phase8/tb/
// quant_gemm_controller_tb.sv, and a 2-cycle read latency instead of 1
// (see quant_gemm_accelerator.sv's header for why).
`timescale 1ns/1ps

module quant_gemm_accelerator_tb;

    localparam int  N            = 4;
    localparam int  DATA_WIDTH   = 8;
    localparam int  ACC_WIDTH    = 32;
    localparam int  M_TILES      = 2;
    localparam int  N_TILES      = 2;
    localparam int  K_TILES      = 2;
    localparam int  SHIFT_AMOUNT = 8;
    localparam int  M_FULL       = M_TILES * N;
    localparam int  N_FULL       = N_TILES * N;
    localparam int  K_FULL       = K_TILES * N;
    localparam int  NN           = N * N;
    localparam int  MT_WIDTH     = $clog2(M_TILES);
    localparam int  NT_WIDTH     = $clog2(N_TILES);
    localparam int  KT_WIDTH     = $clog2(K_TILES);
    localparam int  AVS_WIDTH    = 8;
    localparam time CLK_PERIOD   = 10ns;

    // Register map -- must match phase8/rtl/quant_gemm_accelerator.sv exactly.
    localparam int CONTROL_ADDR   = 0;
    localparam int STATUS_ADDR    = 1;
    localparam int TILE_INFO_ADDR = 2;
    localparam int A_BASE         = 4;
    localparam int B_BASE         = A_BASE + NN;
    localparam int OUT_BASE       = B_BASE + NN;
    localparam int BIAS_BASE      = OUT_BASE + NN;

    logic clk;
    logic rst_n;
    logic avs_write;
    logic avs_read;
    logic [AVS_WIDTH-1:0] avs_address;
    logic [31:0]          avs_writedata;
    logic [31:0]          avs_readdata;

    int errors = 0;
    int checks = 0;

    quant_gemm_accelerator #(
        .N            (N),
        .DATA_WIDTH   (DATA_WIDTH),
        .ACC_WIDTH    (ACC_WIDTH),
        .M_TILES      (M_TILES),
        .N_TILES      (N_TILES),
        .K_TILES      (K_TILES),
        .SHIFT_AMOUNT (SHIFT_AMOUNT),
        .AVS_WIDTH    (AVS_WIDTH)
    ) dut (
        .clk           (clk),
        .rst_n         (rst_n),
        .avs_write     (avs_write),
        .avs_read      (avs_read),
        .avs_address   (avs_address),
        .avs_writedata (avs_writedata),
        .avs_readdata  (avs_readdata)
    );

    // 100 MHz clock.
    initial clk = 1'b0;
    always #(CLK_PERIOD/2) clk = ~clk;

    task automatic avs_write_reg(input int addr, input logic [31:0] data);
        avs_write     <= 1'b1;
        avs_address   <= AVS_WIDTH'(addr);
        avs_writedata <= data;
        @(posedge clk);
        avs_write <= 1'b0;
    endtask

    // 2-cycle uniform read latency (see quant_gemm_accelerator.sv's header):
    // one cycle deeper than gemm_accelerator_tb.sv's avs_read_reg, matching
    // bias_relu's extra pipeline stage on top of gemm_controller's own
    // registered read.
    task automatic avs_read_reg(input int addr, output logic [31:0] data);
        avs_read    <= 1'b1;
        avs_address <= AVS_WIDTH'(addr);
        @(posedge clk);
        avs_read <= 1'b0;
        @(posedge clk);
        #1;
        data = avs_readdata;
    endtask

    logic signed [DATA_WIDTH-1:0] mat_a  [M_FULL][K_FULL];
    logic signed [DATA_WIDTH-1:0] mat_b  [K_FULL][N_FULL];
    logic signed [ACC_WIDTH-1:0]  bias   [N_FULL];
    logic signed [DATA_WIDTH-1:0] expected [M_FULL][N_FULL];
    logic signed [DATA_WIDTH-1:0] result   [M_FULL][N_FULL];

    // Mirrors bias_relu.sv exactly -- same model as
    // quant_gemm_controller_tb.sv's expected_out().
    function automatic int signed expected_out(input int signed acc, input int signed b);
        int signed biased;
        int signed relu;
        int signed shifted;
        biased  = acc + b;
        relu    = (biased < 0) ? 0 : biased;
        shifted = relu >>> SHIFT_AMOUNT;
        return (shifted > 127) ? 127 : shifted;
    endfunction

    task automatic check_val(input logic signed [DATA_WIDTH-1:0] actual,
                              input logic signed [DATA_WIDTH-1:0] expected_val,
                              input string name);
        checks++;
        if (actual !== expected_val) begin
            errors++;
            $error("[FAIL] %s: got %0d, expected %0d", name, actual, expected_val);
        end else begin
            $display("[PASS] %s: got %0d", name, actual);
        end
    endtask

    // Writes this k-tile's A row-slice / B column-slice through A_DATA/
    // B_DATA, then pulses CONTROL.load_done -- unchanged from
    // gemm_accelerator_tb.sv.
    task automatic load_tile_regs(input int mt, input int nt, input int kt);
        for (int row = 0; row < N; row++)
            for (int k = 0; k < N; k++)
                avs_write_reg(A_BASE + row*N + k, {24'b0, mat_a[mt*N + row][kt*N + k]});
        for (int col = 0; col < N; col++)
            for (int k = 0; k < N; k++)
                avs_write_reg(B_BASE + col*N + k, {24'b0, mat_b[kt*N + k][nt*N + col]});
        avs_write_reg(CONTROL_ADDR, 32'h2);   // load_done
    endtask

    // Reads this finished output tile's N*N quantized results through
    // OUT_DATA, then pulses CONTROL.tile_ack.
    task automatic read_tile_regs(input int mt, input int nt);
        logic [31:0] rd;
        for (int i = 0; i < N; i++) begin
            for (int j = 0; j < N; j++) begin
                avs_read_reg(OUT_BASE + i*N + j, rd);
                result[mt*N + i][nt*N + j] = rd[DATA_WIDTH-1:0];
            end
        end
        avs_write_reg(CONTROL_ADDR, 32'h4);   // tile_ack
    endtask

    int seed;

    initial begin
        // --- Reset ---
        rst_n         = 1'b0;
        avs_write     = 1'b0;
        avs_read      = 1'b0;
        avs_address   = '0;
        avs_writedata = '0;
        repeat (2) @(posedge clk);
        rst_n = 1'b1;
        @(posedge clk);

        // --- Build an 8x8x8 problem, a bias vector spanning ReLU-clamp /
        // mid-range / saturation, and the quantized reference result. ---
        seed = 32'hACE1;
        for (int i = 0; i < M_FULL; i++)
            for (int k = 0; k < K_FULL; k++)
                mat_a[i][k] = $random(seed);
        for (int k = 0; k < K_FULL; k++)
            for (int j = 0; j < N_FULL; j++)
                mat_b[k][j] = $random(seed);
        for (int j = 0; j < N_FULL; j++)
            bias[j] = (j - N_FULL/2) * 32'sd20000;

        for (int i = 0; i < M_FULL; i++) begin
            for (int j = 0; j < N_FULL; j++) begin
                automatic int signed acc = 0;
                for (int k = 0; k < K_FULL; k++)
                    acc += int'(mat_a[i][k]) * int'(mat_b[k][j]);
                expected[i][j] = DATA_WIDTH'(expected_out(acc, int'(bias[j])));
            end
        end

        // --- Load BIAS_DATA once, through the register interface, before
        // starting (bias doesn't vary per tile or per K-pass). ---
        for (int j = 0; j < N_FULL; j++)
            avs_write_reg(BIAS_BASE + j, bias[j]);

        // --- Kick off the whole tiled GEMM via CONTROL.start ---
        avs_write_reg(CONTROL_ADDR, 32'h1);

        // --- Host loop: poll STATUS, react to load_req/tile_done -- same
        // structure as gemm_accelerator_tb.sv. ---
        begin
            logic [31:0] status_val, tile_info_val;
            int mt_cur, nt_cur, kt_cur;
            int guard;

            guard = 0;
            forever begin
                avs_read_reg(STATUS_ADDR, status_val);
                if (status_val[0])
                    break;   // done

                if (status_val[1]) begin   // load_req
                    avs_read_reg(TILE_INFO_ADDR, tile_info_val);
                    kt_cur = tile_info_val[KT_WIDTH-1:0];
                    nt_cur = tile_info_val[KT_WIDTH +: NT_WIDTH];
                    mt_cur = tile_info_val[KT_WIDTH+NT_WIDTH +: MT_WIDTH];
                    load_tile_regs(mt_cur, nt_cur, kt_cur);
                end

                if (status_val[2]) begin   // tile_done
                    avs_read_reg(TILE_INFO_ADDR, tile_info_val);
                    kt_cur = tile_info_val[KT_WIDTH-1:0];
                    nt_cur = tile_info_val[KT_WIDTH +: NT_WIDTH];
                    mt_cur = tile_info_val[KT_WIDTH+NT_WIDTH +: MT_WIDTH];
                    read_tile_regs(mt_cur, nt_cur);
                end

                guard++;
                if (guard > 2000) begin
                    checks++;
                    errors++;
                    $error("[FAIL] host loop: exceeded guard iterations without done");
                    break;
                end
            end
            checks++;
            if (!status_val[0]) begin
                errors++;
                $error("[FAIL] whole GEMM: STATUS.done never asserted");
            end else begin
                $display("[PASS] whole GEMM: STATUS.done asserted");
            end
        end

        for (int i = 0; i < M_FULL; i++)
            for (int j = 0; j < N_FULL; j++)
                check_val(result[i][j], expected[i][j], $sformatf("Y[%0d][%0d]", i, j));

        // --- Summary ---
        if (errors == 0)
            $display("\n=== ALL %0d CHECKS PASSED ===\n", checks);
        else
            $display("\n=== %0d/%0d CHECKS FAILED ===\n", errors, checks);

        $finish;
    end

endmodule
