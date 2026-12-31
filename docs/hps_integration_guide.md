# HPS ↔ FPGA Integration Guide (Phase 7 Implementation Notes)

This document is the practical, step-by-step companion to [architecture.md](architecture.md)'s
final design. Where `architecture.md` describes *what* the finished system looks like,
this guide describes *how to get there incrementally* once the systolic array itself
(Phases 1–4) is verified — i.e. the Phase 7 "ARM Cortex-A9 to FPGA Control" work from the
[roadmap](project_learning_roadmap.md).

For the actual Platform Designer / Quartus hardware build this project went through — wrapping
`gemm_accelerator.sv` as an IP component, the WSL1 requirement for `Generate HDL`, and what
each compilation report file means — see [FPGA.md](FPGA.md). This document stays at the RTL
design level; FPGA.md covers the hands-on-the-tools side.

Source: consolidated from project-planning notes on DE1-SoC HPS/FPGA integration
(`DE1 SoC Project Ideas.pdf`).

---

## 1. Why a wrapper, not raw PE access

Linux must never poke `pe.sv`/`systolic_array_2x2.sv` directly. Everything HPS-visible goes
through one new module, `gemm_accelerator.sv`, that owns:

```text
mac.sv
  ↓
pe.sv
  ↓
systolic_array_2x2.sv   (or the parameterized N×N version, phase4/rtl/systolic_array.sv)
  ↓
gemm_accelerator.sv     <-- new: registers + FSM wrapper, the only thing Linux can see
```

`gemm_accelerator` exposes just two things to software: a register file and a `start`/`done`
handshake. Internally it drives the array's skewed feed sequence — the same `run_gemm()` logic
already proven in `phase4/tb/systolic_array_tb.sv`, just implemented as hardware FSM states
instead of testbench tasks:

```systemverilog
typedef enum logic [2:0] {
    IDLE,
    LOAD,
    COMPUTE,   // feeds the skewed A/B sequence into the array
    DRAIN,     // waits for the last product to land
    DONE
} state_t;
```

Conceptual port list for the first (2×2, no-DMA) version:

```systemverilog
module gemm_accelerator (
    input  logic clk,
    input  logic rst_n,
    input  logic start,
    input  logic signed [7:0]  A [0:1][0:1],
    input  logic signed [7:0]  B [0:1][0:1],
    output logic signed [31:0] C [0:1][0:1],
    output logic done
);
```

---

## 2. Register map (first version — 2×2, register-fed)

Matches the roadmap's Phase 7 example, sized for the 2×2 array so it can be validated against
the exact numbers already used in `phase3/tb/systolic_array_2x2_tb.sv` (`A×B = [[19,22],[43,50]]`):

| Offset | Register | Notes |
|---|---|---|
| `0x00` | `CONTROL` | bit 0 = `START` (write 1 to launch) |
| `0x04` | `STATUS`  | bit 0 = `DONE` |
| `0x10` | `A00` | |
| `0x14` | `A01` | |
| `0x18` | `A10` | |
| `0x1C` | `A11` | |
| `0x20` | `B00` | |
| `0x24` | `B01` | |
| `0x28` | `B10` | |
| `0x2C` | `B11` | |
| `0x30` | `C00` | read-only, valid once `DONE=1` |
| `0x34` | `C01` | read-only |
| `0x38` | `C10` | read-only |
| `0x3C` | `C11` | read-only |

Handshake sequence:

```text
write A
write B
  ↓
write CONTROL.START = 1
  ↓
FPGA computes (LOAD → COMPUTE → DRAIN)
  ↓
poll STATUS.DONE
  ↓
read C00..C11
```

This is the **first Hardware/Software co-design milestone** — get this working before touching
DMA, tiling, or the 4×4 array's Avalon interface.

### 2.1 What was actually built (tiled, N=4)

By the time Phase 7 was reached, Phases 5–6 had already replaced the register-fed 2×2 array
above with a full `feed_controller.sv` (BRAM-backed, N=4) and `gemm_controller.sv` (tiles an
`M_TILES × N_TILES × K_TILES` grid). `phase7/rtl/gemm_accelerator.sv` wraps *that* stack, not
the simplified 2×2 sketch — the register map below is what's actually implemented and
verified (373/373 checks passing in simulation as of this writing), and `phase7/sw/gemm_test.c`
is the matching Linux host program:

| Word addr | Register | Notes |
|---|---|---|
| `0` | `CONTROL` | write: bit0=`start`, bit1=`load_done`, bit2=`tile_ack` (one-shot pulses) |
| `1` | `STATUS`  | read: bit0=`done`, bit1=`load_req`, bit2=`tile_done` |
| `2` | `TILE_INFO` | read: `{m_tile, n_tile, k_tile}` packed low-to-high, tells the host which tile to load/read next |
| `4 .. 4+NN-1` | `A_DATA[0..NN-1]` | write: `A[m_tile][k_tile]` row-slice, `idx = row*N + k` |
| `4+NN .. 4+2NN-1` | `B_DATA[0..NN-1]` | write: `B[k_tile][n_tile]` col-slice, `idx = col*N + k` |
| `4+2NN .. 4+3NN-1` | `OUT_DATA[0..NN-1]` | read: finished tile's `C[i][j]`, `idx = i*N + j` |

(`NN = N*N` = 16 for the default `N=4`.)

Host sequence — poll `STATUS`, react to whichever bits are set, same shape as the 2×2 version
above but per-tile instead of once for the whole matrix:

```text
write CONTROL.start = 1
  ↓
loop:
  read STATUS
  if load_req:  read TILE_INFO -> write A_DATA/B_DATA -> write CONTROL.load_done
  if tile_done: read TILE_INFO -> read OUT_DATA -> write CONTROL.tile_ack
  if done: break
```

**The one genuinely tricky hardware detail this register map has that the 2×2 sketch didn't:**
`STATUS`/`TILE_INFO` are combinational (0-cycle) reads, but `OUT_DATA` comes from a BRAM with
its own 1-cycle registered read latency (see `phase5/rtl/activation_buffer.sv`'s header on why).
Avalon-MM only lets a slave declare *one* fixed read latency for its whole address range, so
`gemm_accelerator.sv` adds one explicit register stage to `STATUS`/`TILE_INFO` reads to match
`OUT_DATA`'s natural latency — making the entire interface a uniform 1-cycle-latency slave.
**When wiring this into Platform Designer, set this Avalon-MM slave's "Read Latency" parameter
to 1** — getting this wrong (leaving it at the default 0) is exactly the kind of bug that looks
like "reads are always one register behind" on real hardware, for the same reason the read-side
race conditions did in simulation (see the Phase 5/6 "What I Learned" sections in the roadmap).

---

## 3. Avalon-MM slave interface

Don't hand-write raw AXI for the HPS-FPGA bridge. Wrap `gemm_accelerator` as an **Avalon-MM
slave** and let Quartus Platform Designer (formerly Qsys) generate the AXI3 translation:

```text
ARM AXI
  ↓
HPS-to-FPGA bridge
  ↓
Platform Designer Interconnect
  ↓
Avalon-MM
  ↓
gemm_accelerator (your RTL)
```

Slave port shape:

```systemverilog
input  logic        avs_write;
input  logic        avs_read;
input  logic [5:0]  avs_address;
input  logic [31:0] avs_writedata;
output logic [31:0] avs_readdata;
```

Write-side decode example:

```systemverilog
if (avs_write) begin
    case (avs_address)
        6'h04: A00 <= avs_writedata[7:0];
        6'h05: A01 <= avs_writedata[7:0];
        // ...
    endcase
end
```

Read-side decode example:

```systemverilog
case (avs_address)
    6'h00: avs_readdata = {31'b0, done};
    6'h0C: avs_readdata = C00;
    // ...
endcase
```

These two snippets are the illustrative sketch for the simple 2×2 register file above. The
actual implementation (`phase7/rtl/gemm_accelerator.sv`) decodes the tiled register map from
section 2.1 instead, and — because `OUT_DATA` reads come from a real BRAM with 1-cycle latency
— registers its read-side output rather than assigning `avs_readdata` combinationally the way
`C00` is above. See that file's header comment for the exact address decode.

---

## 4. Wiring it up in Platform Designer

```text
HPS
 │
 │ Lightweight HPS-to-FPGA bridge
 ▼
Avalon Interconnect
 │
 ▼
gemm_accelerator (Avalon-MM slave)
```

Also connect, from the HPS component:

```text
HPS Clock → accelerator clk
HPS Reset → accelerator reset
```

Per Intel's Cyclone V HPS design guidelines: the **Lightweight HPS-to-FPGA bridge** is meant
for low-bandwidth control/status register access (fixed 32-bit); real memory traffic (tiled
activations/weights once Phase 5/6 land) should go over the general **HPS-to-FPGA bridge**
instead. For the register-only first version, Lightweight HPS-to-FPGA alone is sufficient:

```text
Linux
  ↓
Lightweight HPS-to-FPGA bridge
  ↓
gemm_accelerator registers
  ↓
2×2 array
```

---

## 5. Linux-side access — staged progression

Don't start with a kernel driver. Three stages, in order:

### Stage 1 — `/dev/mem` + `mmap()` (prototype)

```c
int fd = open("/dev/mem", O_RDWR | O_SYNC);

void *virtual_base = mmap(
    NULL, MAP_SIZE,
    PROT_READ | PROT_WRITE, MAP_SHARED,
    fd, FPGA_BASE
);

volatile uint32_t *accel = (volatile uint32_t *)virtual_base;

accel[A00] = 1;  accel[A01] = 2;
accel[A10] = 3;  accel[A11] = 4;
accel[B00] = 5;  accel[B01] = 6;
accel[B10] = 7;  accel[B11] = 8;

accel[CONTROL] = 1;
while (!(accel[STATUS] & 1));

printf("%d\n", accel[C00]);
printf("%d\n", accel[C01]);
printf("%d\n", accel[C10]);
printf("%d\n", accel[C11]);
```

Target output (`gemm_test.c`, the reference case shared with `systolic_array_2x2_tb.sv`):

```text
A:            B:
1 2           5 6
3 4           7 8

Running FPGA accelerator...

C:
19 22
43 50

PASS
```

This is the milestone that proves ARM Cortex-A9 → HPS bridge → FPGA GEMM → result is
actually wired correctly end to end — the point where the project stops being "an RTL
exercise" and becomes a hardware/software co-design project.

**Actual status:** `phase7/sw/gemm_test.c` implements this Stage-1 host program against the
real tiled register map from section 2.1 (an 8×8×8 GEMM over the 4×4 array, not the 2×2 example
above). It has been cross-compiled (`arm-linux-gnueabihf-gcc -static`, from a WSL1 Ubuntu
instance — there's still no ARM toolchain on the Windows dev machine itself) and **run for
real on the DE1-SoC**: it prints the computed 8×8×8 result matrix and `PASS`, matching a
software-computed reference element-by-element. This is on top of, and consistent with, the
Questa simulation of the RTL side (`phase7/tb/gemm_accelerator_tb.sv`, 373/373 checks) — the
same register sequence, now also proven correct on real silicon, not just in simulation. See
[FPGA.md](FPGA.md) Part 5 for the full hardware bring-up log and Part 5.7 for the actual
passing run.

### Stage 2 — UIO

```text
Linux
  ↓
UIO (userspace I/O)
  ↓
FPGA accelerator
```

Same register access pattern as Stage 1, but through the UIO framework instead of raw
`/dev/mem`, so the mapping is scoped, named, and doesn't require blanket physical-memory access.

### Stage 3 — Kernel driver (production-like, optional)

```text
Linux application
  ↓
Linux kernel driver  (/dev/tiny_npu)
```

```c
int fd = open("/dev/tiny_npu", O_RDWR);
ioctl(fd, NPU_START, ...);
```

Only worth doing once Stage 1 is solid and you want the polish of a real device node +
`ioctl` interface instead of raw MMIO in userspace.

---

## 6. Beyond 2×2 / 4×4: stop moving matrices through registers

Per-element registers (`A00`, `A01`, ...) are fine for a 2×2 or even 4×4 array. They do
**not** scale to 64×64 or 128×128 — that's hundreds of MMIO writes per GEMM call for no
good reason. Once tiling (roadmap Phase 6) is in place, split control and data onto separate
paths:

```text
Linux / ARM
     │
     │ control (START, DONE, M, N, K)
     ▼
Lightweight HPS-to-FPGA
     │
     ▼
Accelerator
```

```text
HPS DDR
     │
     │ high-bandwidth data (activations, weights, outputs)
     ▼
FPGA Buffer (BRAM, Phase 5)
     │
     ▼
Systolic Array
```

- **Control plane** — `START`/`DONE`/`M`/`N`/`K` register writes — stays on the Lightweight
  HPS-to-FPGA bridge.
- **Data plane** — activations, weights, outputs — moves over the general HPS-to-FPGA bridge
  (configurable 32/64/128-bit) or shared DDR, not per-element registers.

This matches Intel's own guidance: Lightweight HPS-to-FPGA is for control/status peripherals;
bulk memory traffic belongs on HPS-to-FPGA.

---

## 7. Final step — DMA

The step that turns this from "GEMM accelerator" into something NPU-shaped: the FPGA moves
its own data instead of the CPU shuffling it word-by-word.

```text
Linux
  │  model / input
  ▼
HPS DDR
  │
  │  DMA
  ▼
┌──────────────── FPGA ──────────────┐
│ Activation Buffer                  │
│ Weight Buffer                      │
│   ↓                                │
│ 4×4 / 8×8 Systolic Array           │
│   ↓                                │
│ Accumulator                        │
│   ↓                                │
│ ReLU                                │
│   ↓                                │
│ Output Buffer                      │
└────────┬────────────────────────────┘
         │  DMA
         ▼
      HPS DDR
         │
         ▼
       Linux
```

Software no longer loops over individual registers:

```c
// gone once DMA is in place:
for (...) { fpga_register = data[i]; }
```

It just points the accelerator at DDR addresses and starts it:

```text
Input buffer address  = XXXXX
Weight buffer address = XXXXX
Output address         = XXXXX
START
```

---

## 8. Recommended build order

```text
mac.sv                          -- done (Phase 1)
  ↓
pe.sv                           -- done (Phase 2)
  ↓
systolic_array_2x2.sv           -- done (Phase 3)
  ↓
systolic_array.sv (N×N)         -- done (Phase 4, default N=4)
  ↓
activation/weight/output_buffer -- done (Phase 5, BRAM + feed_controller.sv FSM)
  ↓
gemm_controller.sv              -- done (Phase 6: IDLE→LOAD→RUN→TILE_DONE→ALL_DONE, tiled)
  ↓
gemm_accelerator.sv             -- done (Phase 7: Avalon-MM register file wrapping gemm_controller.sv)
  ↓
Avalon-MM slave registers       -- done, simulated (373/373 checks pass, see phase7/tb/gemm_accelerator_tb.sv)
  ↓
Platform Designer               -- done -- gemm_accelerator wired to clk_0/avalon_slave_0 (see FPGA.md §2.2-2.3)
  ↓
HPS Lightweight Bridge          -- done -- gemm_accelerator lands at offset 0x0000-0x03ff
  ↓
Generate HDL + Quartus compile  -- done -- soc_system.sof produced, 0 errors, timing met (see FPGA.md §2.4-2.5, §3)
  ↓
Program the DE1-SoC             -- done -- programmed via command-line quartus_pgm (see FPGA.md §5.4)
  ↓
Linux boots from SD card        -- done -- Terasic's console image, MSEL=00000 (see FPGA.md §5.1-5.2)
  ↓
Linux /dev/mem register access  -- done -- CONTROL.start write -> STATUS load_req bit confirmed live (FPGA.md §5.5-5.6)
  ↓
gemm_test.c                     -- done -- cross-compiled, run on real hardware, 8x8x8 GEMM matches reference: PASS
```

The Avalon-MM register interface is done and verified in simulation, *and now verified live on
real hardware too*: `gemm_accelerator.sv` is wired into `soc_system.qsys`, `Generate HDL` and
`Start Compilation` both succeed, `soc_system.sof` fits comfortably (12% ALMs, 16/87 DSP
blocks — exactly matching the 16 PEs in the default N=4 array) and meets timing on every
checked corner, the board boots Linux from an SD card, and a small `mmap()`-based tool running
under that Linux confirms `gemm_accelerator`'s registers respond correctly over the real
HPS-to-FPGA bridge (`STATUS` reads `0x0` at reset, then `0x2` — `load_req` — right after
writing `CONTROL.start`, matching the `IDLE→LOAD` transition from simulation exactly). See
[FPGA.md](FPGA.md) Part 5 for the full account, including three separate `/dev/mem` issues
that had to be diagnosed and cleared before that read/write worked at all.

(The HPS Preloader/BSP was never actually regenerated, despite the Assembler's warning 11713
suggesting it — `gemm_accelerator` only adds a new Avalon-MM slave on the fabric side of an
already-existing bridge, it doesn't touch the HPS component's own pin-mux/clock configuration,
and the board booted and the bridge worked correctly against the stock Preloader. Worth
keeping in mind if a future change *does* touch HPS-side settings.)

`gemm_test.c` has since been cross-compiled and run against the real HPS Linux image on the
board: a full 8×8×8 GEMM, driven entirely through the register interface just described, prints
and matches the software reference element-by-element — `PASS`. **Phase 7's completion
criterion is met**: a Linux application running on the ARM Cortex-A9 starts the accelerator,
waits for completion, and retrieves correct results, over real hardware. DMA (the remaining
piece of the "beyond 4×4" picture in section 6/7) is future work, not required for Phase 7
itself.

---

## 9. What this project ties together

```text
SystemVerilog / RTL
        +
Computer Architecture
        +
Systolic Array / NPU design
        +
Memory Hierarchy
        +
SoC Interconnect (Avalon-MM, HPS-FPGA bridges)
        +
Embedded Linux
        +
Device Driver development
```

See also: [architecture.md](architecture.md) for the final target design (register map,
mermaid diagrams, cycle-accurate timing table) and the
[learning roadmap](project_learning_roadmap.md) for how Phase 7 fits
into the overall 10-phase plan.
