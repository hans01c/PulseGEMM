// Linux-side host program for the Phase 7 GEMM accelerator
// (phase7/rtl/gemm_accelerator.sv), Stage 1 of the integration path in
// docs/hps_integration_guide.md: /dev/mem + mmap(), no driver.
//
// NOT built or run on real hardware -- there is no DE1-SoC ARM/Linux
// environment available in this development setup. This mirrors, byte
// for byte, the register map that phase7/tb/gemm_accelerator_tb.sv
// exercises in simulation (373/373 checks passing as of this writing),
// but the actual mmap()/physical-address path has not been exercised on
// a real HPS. Treat this as a correctly-reasoned starting point to build
// and test on the board, not as a verified artifact.
//
// Register map word offsets -- MUST match phase7/rtl/gemm_accelerator.sv's
// localparams exactly. N/M_TILES/N_TILES/K_TILES below match the exact
// configuration phase7/tb/gemm_accelerator_tb.sv verified in simulation;
// change all four together (both here and in the RTL instantiation) if
// you need a different tile grid or array size.
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/mman.h>

#define N        4    // tile size (must match the systolic_array/feed_controller N)
#define M_TILES  2
#define N_TILES  2
#define K_TILES  2
#define NN       (N * N)

#define M_FULL   (M_TILES * N)
#define N_FULL   (N_TILES * N)
#define K_FULL   (K_TILES * N)

// Word offsets -- see phase7/rtl/gemm_accelerator.sv's header comment.
#define CONTROL_ADDR   0
#define STATUS_ADDR    1
#define TILE_INFO_ADDR 2
#define A_BASE         4
#define B_BASE         (A_BASE + NN)
#define OUT_BASE       (B_BASE + NN)

// CONTROL bits (write, one-shot pulses).
#define CTRL_START     (1u << 0)
#define CTRL_LOAD_DONE (1u << 1)
#define CTRL_TILE_ACK  (1u << 2)

// STATUS bits (read-only).
#define STAT_DONE      (1u << 0)
#define STAT_LOAD_REQ  (1u << 1)
#define STAT_TILE_DONE (1u << 2)

// TILE_INFO field widths -- $clog2(M_TILES/N_TILES/K_TILES) in the RTL.
// M_TILES=N_TILES=K_TILES=2 here, so each field is exactly 1 bit; widen
// these (and the shifts below) if you change the tile counts to values
// that need more bits.
#define KT_WIDTH 1
#define NT_WIDTH 1
#define MT_WIDTH 1

// Lightweight HPS-to-FPGA bridge base address on Cyclone V / DE1-SoC.
// This is the standard address from Intel's Cyclone V HPS memory map and
// Terasic's own DE1-SoC examples -- confirm it against your own Platform
// Designer address map / .sopcinfo before trusting it; it is NOT
// independently verified against this project's own hardware build.
#define FPGA_LW_BASE  0xFF200000
#define FPGA_LW_SPAN  0x00200000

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

    // --- Build an 8x8x8 test problem (same shape phase7/tb/gemm_accelerator_tb.sv
    // verifies in simulation) and its reference result, computed here in
    // software so the printed result can be checked by eye. ---
    int8_t mat_a[M_FULL][K_FULL];
    int8_t mat_b[K_FULL][N_FULL];
    int32_t expected[M_FULL][N_FULL];
    int32_t result[M_FULL][N_FULL];

    srand(42);
    for (int i = 0; i < M_FULL; i++)
        for (int k = 0; k < K_FULL; k++)
            mat_a[i][k] = (int8_t)((rand() % 41) - 20);   // small values, easy to eyeball
    for (int k = 0; k < K_FULL; k++)
        for (int j = 0; j < N_FULL; j++)
            mat_b[k][j] = (int8_t)((rand() % 41) - 20);

    for (int i = 0; i < M_FULL; i++)
        for (int j = 0; j < N_FULL; j++) {
            int32_t acc = 0;
            for (int k = 0; k < K_FULL; k++)
                acc += (int32_t)mat_a[i][k] * (int32_t)mat_b[k][j];
            expected[i][j] = acc;
        }

    // --- Kick off the whole tiled GEMM ---
    accel[CONTROL_ADDR] = CTRL_START;

    // --- Host loop: poll STATUS, react to load_req/tile_done ---
    // (identical structure to phase7/tb/gemm_accelerator_tb.sv's host
    // process, just C instead of SystemVerilog.)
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
                for (int j = 0; j < N; j++)
                    result[m_tile*N + i][n_tile*N + j] =
                        (int32_t)accel[OUT_BASE + i*N + j];
            accel[CONTROL_ADDR] = CTRL_TILE_ACK;
        }
    }

    // --- Compare and print ---
    int mismatches = 0;
    for (int i = 0; i < M_FULL; i++) {
        for (int j = 0; j < N_FULL; j++) {
            if (result[i][j] != expected[i][j])
                mismatches++;
            printf("%8d", result[i][j]);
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
