// Linux-side host program for the Phase 8 quantized-linear-layer accelerator
// (phase8/rtl/quant_gemm_accelerator.sv): Y = requantize(ReLU(X*W + b)),
// driven entirely over /dev/mem + mmap(), same Stage-1 access pattern as
// phase7/sw/gemm_test.c.
//
// Register map word offsets and tile shape below MUST match
// phase8/rtl/quant_gemm_accelerator.sv's localparams exactly -- see that
// file's header comment. This mirrors the exact configuration
// phase8/tb/quant_gemm_accelerator_tb.sv verified in simulation
// (N=4, M_TILES=N_TILES=K_TILES=2, an 8x8x8 problem): change all of these
// together (here, in the RTL instantiation, and in the actual Platform
// Designer build) if you need a different shape.
//
// NOT built or run on real hardware in this development setup -- same
// caveat as gemm_test.c: no ARM cross-compiler or DE1-SoC Linux
// environment here to actually exercise the mmap()/physical-address path.
// The register sequence below is exactly what
// phase8/tb/quant_gemm_accelerator_tb.sv drives in simulation (65/65
// checks passing as of this writing), just replayed in C instead of
// SystemVerilog.
//
// Scope note: this demonstrates *one* quantized linear layer at the tile
// shape actually built and verified (8x8x8). Chaining two differently-
// shaped layers into a real MNIST classifier (784->128 ReLU, 128->10) --
// the roadmap's Phase 8 mini project -- needs a *different* hardware
// build: M_TILES/N_TILES/K_TILES are compile-time RTL parameters, fixed
// at synthesis time, and 784/128/10 don't divide evenly by N=4 the way
// 8/8/8 does (10 needs zero-padding to 12). That's new Platform Designer
// wiring and a new Quartus compile, not just new C code -- out of scope
// for this file, which closes the loop on the hardware actually built.
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/mman.h>

#define N        4    // tile size (must match systolic_array/feed_controller N)
#define M_TILES  2
#define N_TILES  2
#define K_TILES  2
#define NN       (N * N)
#define N_FULL   (N_TILES * N)   // one bias value per full output column

#define M_FULL   (M_TILES * N)
#define K_FULL   (K_TILES * N)

// Word offsets -- see phase8/rtl/quant_gemm_accelerator.sv's header comment.
#define CONTROL_ADDR   0
#define STATUS_ADDR    1
#define TILE_INFO_ADDR 2
#define A_BASE         4
#define B_BASE         (A_BASE + NN)
#define OUT_BASE       (B_BASE + NN)
#define BIAS_BASE      (OUT_BASE + NN)

// CONTROL bits (write, one-shot pulses).
#define CTRL_START     (1u << 0)
#define CTRL_LOAD_DONE (1u << 1)
#define CTRL_TILE_ACK  (1u << 2)

// STATUS bits (read-only).
#define STAT_DONE      (1u << 0)
#define STAT_LOAD_REQ  (1u << 1)
#define STAT_TILE_DONE (1u << 2)

// TILE_INFO field widths -- $clog2(M_TILES/N_TILES/K_TILES) in the RTL.
#define KT_WIDTH 1
#define NT_WIDTH 1
#define MT_WIDTH 1

// Requantization shift -- must match quant_gemm_accelerator.sv's
// SHIFT_AMOUNT parameter (see phase8/rtl/bias_relu.sv).
#define SHIFT_AMOUNT 8

// Lightweight HPS-to-FPGA bridge base address -- same as gemm_test.c;
// same caveat: not independently verified against this project's own
// hardware build, confirm against your Platform Designer address map.
#define FPGA_LW_BASE  0xFF200000
#define FPGA_LW_SPAN  0x00200000

// Bias-add / ReLU / requantize reference model -- must match
// phase8/rtl/bias_relu.sv exactly (see that file's header, and
// phase8/tb/bias_relu_tb.sv's expected_out()).
static int32_t requantize(int32_t acc, int32_t bias) {
    int64_t biased = (int64_t)acc + (int64_t)bias;
    int64_t relu   = (biased < 0) ? 0 : biased;
    int64_t shifted = relu >> SHIFT_AMOUNT;
    if (shifted > 127) shifted = 127;
    return (int32_t)shifted;
}

int main(void) {
    int fd = open("/dev/mem", O_RDWR | O_SYNC);
    if (fd < 0) {
        perror("open /dev/mem");
        return 1;
    }

    void *virtual_base = mmap(NULL, FPGA_LW_SPAN, PROT_READ | PROT_WRITE,
                               MAP_SHARED, fd, FPGA_LW_BASE);
    if (virtual_base == MAP_FAILED) {
        perror("mmap");
        close(fd);
        return 1;
    }

    // Word-addressed, matching the RTL's avs_address convention: index
    // this pointer directly with the register map's word offsets above,
    // don't multiply by 4 yourself.
    volatile uint32_t *accel = (volatile uint32_t *)virtual_base;

    // --- Build an 8x8x8 quantized-linear-layer test problem (same shape
    // phase8/tb/quant_gemm_accelerator_tb.sv verifies in simulation) and
    // its reference result, computed here in software. The bias range is
    // deliberately wide enough to exercise all three regions of
    // requantize() -- ReLU-clamped to 0, mid-range, and saturated to
    // 127 -- the same way the testbench's bias vector does. ---
    int8_t  mat_a[M_FULL][K_FULL];
    int8_t  mat_b[K_FULL][N_FULL];
    int32_t bias[N_FULL];
    int32_t expected[M_FULL][N_FULL];
    int32_t result[M_FULL][N_FULL];

    srand(42);
    for (int i = 0; i < M_FULL; i++)
        for (int k = 0; k < K_FULL; k++)
            mat_a[i][k] = (int8_t)((rand() % 41) - 20);
    for (int k = 0; k < K_FULL; k++)
        for (int j = 0; j < N_FULL; j++)
            mat_b[k][j] = (int8_t)((rand() % 41) - 20);
    for (int j = 0; j < N_FULL; j++)
        bias[j] = (j - N_FULL / 2) * 20000;

    for (int i = 0; i < M_FULL; i++)
        for (int j = 0; j < N_FULL; j++) {
            int32_t acc = 0;
            for (int k = 0; k < K_FULL; k++)
                acc += (int32_t)mat_a[i][k] * (int32_t)mat_b[k][j];
            expected[i][j] = requantize(acc, bias[j]);
        }

    // --- Load BIAS_DATA once, before starting (bias doesn't vary per
    // tile or per K-pass, unlike A_DATA/B_DATA). ---
    for (int j = 0; j < N_FULL; j++)
        accel[BIAS_BASE + j] = (uint32_t)bias[j];

    // --- Kick off the whole tiled quantized GEMM ---
    accel[CONTROL_ADDR] = CTRL_START;

    // --- Host loop: poll STATUS, react to load_req/tile_done ---
    // (identical structure to gemm_test.c and
    // phase8/tb/quant_gemm_accelerator_tb.sv's host process.)
    for (;;) {
        uint32_t status = accel[STATUS_ADDR];
        if (status & STAT_DONE)
            break;

        uint32_t tile_info = accel[TILE_INFO_ADDR];
        int k_tile = tile_info & ((1u << KT_WIDTH) - 1);
        int n_tile = (tile_info >> KT_WIDTH) & ((1u << NT_WIDTH) - 1);
        int m_tile = (tile_info >> (KT_WIDTH + NT_WIDTH)) & ((1u << MT_WIDTH) - 1);

        if (status & STAT_LOAD_REQ) {
            for (int row = 0; row < N; row++)
                for (int k = 0; k < N; k++)
                    accel[A_BASE + row*N + k] =
                        (uint32_t)(uint8_t)mat_a[m_tile*N + row][k_tile*N + k];
            for (int col = 0; col < N; col++)
                for (int k = 0; k < N; k++)
                    accel[B_BASE + col*N + k] =
                        (uint32_t)(uint8_t)mat_b[k_tile*N + k][n_tile*N + col];
            accel[CONTROL_ADDR] = CTRL_LOAD_DONE;
        }

        if (status & STAT_TILE_DONE) {
            for (int i = 0; i < N; i++)
                for (int j = 0; j < N; j++) {
                    // OUT_DATA holds a sign-extended INT8 quantized value
                    // in a 32-bit word -- sign-extend it back out of the
                    // low byte rather than trusting the raw word (an
                    // int8_t cast does this correctly).
                    int8_t q = (int8_t)(accel[OUT_BASE + i*N + j] & 0xFF);
                    result[m_tile*N + i][n_tile*N + j] = (int32_t)q;
                }
            accel[CONTROL_ADDR] = CTRL_TILE_ACK;
        }
    }

    // --- Compare and print ---
    int mismatches = 0;
    for (int i = 0; i < M_FULL; i++) {
        for (int j = 0; j < N_FULL; j++) {
            if (result[i][j] != expected[i][j])
                mismatches++;
            printf("%5d", result[i][j]);
        }
        printf("\n");
    }
    if (mismatches == 0)
        printf("PASS\n");
    else
        printf("FAIL (%d mismatches)\n", mismatches);

    munmap(virtual_base, FPGA_LW_SPAN);
    close(fd);
    return mismatches == 0 ? 0 : 1;
}
