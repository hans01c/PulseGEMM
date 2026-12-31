# PulseGEMM

**Tiny INT8 Edge AI Accelerator** — a parameterized INT8 systolic-array GEMM accelerator for the **Terasic DE1-SoC**
(Intel Cyclone V: ARM Cortex-A9 HPS + FPGA fabric), built up phase by phase from a single
MAC unit to a full ARM/Linux-controlled edge AI accelerator.

This repo follows the [project-based learning roadmap](docs/project_learning_roadmap.md)
in `docs/`, which breaks the build into 10 phases (Phase 0 → Phase 9). The
[final architecture](docs/architecture.md) and the
[HPS↔FPGA integration guide](docs/hps_integration_guide.md) describe where this is headed
and how to get there. [**FPGA.md**](docs/FPGA.md) covers the hands-on-the-tools side: how to
run the RTL simulation, and how the real Platform Designer/Quartus hardware build was actually
done (including what every compilation report file means).

---

## Status

| Phase | Description | Status |
|---|---|---|
| 0 | FPGA toolchain bring-up (switch → LED, counter → LED) | ✅ Done (on hardware) |
| 1 | INT8 MAC unit (`psum += a*b`) | ✅ Done — [`phase1/`](phase1) |
| 2 | Systolic Processing Element (MAC + forwarding) | ✅ Done — [`phase2/`](phase2) |
| 3 | 2×2 systolic array, hand-wired | ✅ Done — [`phase3/`](phase3) |
| 4 | Parameterized N×N systolic array (`generate` loops, default N=4) | ✅ Done — [`phase4/`](phase4) |
| 5 | On-chip BRAM buffering (activation/weight/output) | ✅ Done — [`phase5/`](phase5) (activation/weight/output buffers + `feed_controller.sv` FSM) |
| 6 | Tiled GEMM (matrices larger than the physical array) | ✅ Done — [`phase6/`](phase6) (`gemm_controller.sv`: accumulates across K-tiles, drains one output tile at a time) |
| 7 | ARM Cortex-A9 ↔ FPGA control (Avalon-MM, `/dev/mem`, Linux) | ✅ Done — [`phase7/`](phase7) (`gemm_test.c` cross-compiled and run on real hardware: a full 8×8×8 GEMM, driven entirely from Linux on the HPS over `/dev/mem`, matches the software reference element-by-element — `PASS` — see [FPGA.md Part 5](docs/FPGA.md)) |
| 8 | Quantized linear layer + ReLU (edge AI inference) | 🟡 In progress — [`phase8/`](phase8): bias-add → ReLU → requantize RTL verified in simulation (8×8×8 quantized linear layer); not yet synthesized or run on the board, MNIST mini project not started |
| 9 | Performance benchmarking (ARM CPU vs. FPGA, array-size sweep) | ⬜ Not started |

**Verification note:** all RTL/testbenches for Phases 1–7 have been compiled and simulated
with Questa*-Intel FPGA Starter Edition (bundled with Quartus Prime Lite 25.1) — **373/373
checks pass** across `mac_tb`, `pe_tb`, `systolic_array_2x2_tb`, `systolic_array_tb`,
`activation_buffer_tb`, `weight_buffer_tb`, `output_buffer_tb`, `feed_controller_tb`,
`gemm_controller_tb`, and `gemm_accelerator_tb`. `feed_controller_tb`'s random-matrix result
cross-checks exactly against `systolic_array_tb`'s independently-verified numbers for the same
seed; `gemm_controller_tb`/`gemm_accelerator_tb` each compute a full 8×8×8 GEMM (twice the
physical array's size in every dimension) via 8 tile-passes and match a plain triple-loop
reference model element-by-element — `gemm_accelerator_tb` does this entirely through the
Avalon-MM register interface (`avs_write`/`avs_read`), not direct signal access, so it's
verifying the actual register map `phase7/sw/gemm_test.c` talks to. **`gemm_test.c` itself has
now been cross-compiled and run on the real board**, computing a full 8×8×8 GEMM entirely
through `/dev/mem` and matching the software reference element-by-element (`PASS`) — see
`docs/FPGA.md` Part 5 for the full hardware bring-up and verification log.

**Phase 8 (simulation only so far):** a further **148/148 checks pass** — `bias_relu_tb` (18),
`quant_gemm_controller_tb` (65), and `quant_gemm_accelerator_tb` (65). The last one computes an
8×8×8 quantized linear layer, `Y = requantize(ReLU(X*W + b))`, entirely through the Avalon-MM
register interface. Requantization is currently a fixed right-shift with saturation, not a
per-layer scale factor. The host program `phase8/sw/quant_test.c` cross-compiles cleanly but has
not been run on hardware: `quant_gemm_accelerator.sv` still needs to be wired into Platform
Designer (with a read latency of 2) and compiled in Quartus.

Two classes of bugs were found and fixed along the way, both in verification/glue code, never
in the arithmetic RTL itself:
- **Same-edge NBA races** (Phases 2–5): reading a DUT output (or a status flag like `done`)
  immediately after the `@(posedge clk)` that updates it races that update, because the
  SystemVerilog LRM does not guarantee testbench resumption happens after the DUT's own
  non-blocking assignment for the same edge. Fix: a `#1` settle delay after the edge, before
  reading — see the `#1` comments in `phase2/tb/pe_tb.sv`, `phase3/tb/systolic_array_2x2_tb.sv`,
  `phase4/tb/systolic_array_tb.sv`, `phase5/tb/activation_buffer_tb.sv`, and
  `phase5/tb/feed_controller_tb.sv`.
- **A stale-done handshake bug between two chained FSMs** (Phase 6): `gemm_controller.sv`
  checked `feed_controller`'s `done` output in the very same cycle it asserted `start`, and
  could see `done` still high from the *previous* pass (`feed_controller` needs one cycle after
  seeing `start` to clear it). Fix, in `feed_controller.sv`: gate `done` combinationally with
  `!start` (`assign done = done_reg && !start;`) so it reads 0 the instant a new `start` is
  accepted, not one cycle later — a general lesson for any two-FSM done/start handshake, not
  a testbench-only issue this time.

All simulation runs and their logs are kept under `run/<timestamp>-<name>/`.

**Hardware build status:** `quartus_project/de1_soc_GHRD/` wraps `gemm_accelerator.sv` as a
Platform Designer IP component (hand-written `_hw.tcl`, since the Component Editor GUI's
drag-and-drop signal reassignment didn't work in this environment) and wires it into Terasic's
DE1-SoC Golden Hardware Reference Design at Lightweight HPS-to-FPGA offset `0x0000`–`0x03ff`.
`Generate HDL` and a full `Start Compilation` both succeed: `soc_system.sof` fits at 12% ALM
utilization with 16/87 DSP blocks used — matching the 16 PEs in the default 4×4 array exactly
— and meets timing on every checked corner.

**The board has been programmed, and `gemm_test.c` runs on it correctly.** A minimal
cross-compiled `mmap()`-based register tool (`phase7/sw/devmem_mini.c`, since this console
image ships neither `devmem` nor a compiler) first confirmed the register interface itself —
`STATUS` reads `0x00000000` at reset, then `0x00000002` right after writing `CONTROL.start`,
the `load_req` bit `gemm_controller.sv`'s FSM sets on its `IDLE→LOAD` transition — before the
full `gemm_test.c` (cross-compiled the same way) was run for real: an 8×8×8 GEMM, entirely
driven from Linux on the HPS over `/dev/mem`, printed and matched against the software
reference, **`PASS`**. Getting here needed working around several unrelated board/OS issues —
wrong UART driver guessed first (FTDI assumed, actually Silicon Labs CP2105), the Quartus
Programmer GUI failing silently where the command-line `quartus_pgm` didn't, FPGA
configuration being lost across HPS reboots, and three stacked `/dev/mem` access issues
(`STRICT_DEVMEM`, a U-Boot script silently discarding a hand-set `bootargs`, and `read()`-based
tools not working on MMIO regions the way `mmap()` does) — all documented in
[docs/FPGA.md Part 5](docs/FPGA.md). Phase 7 is complete.

---

## Repository layout

```text
.
├── docs/
│   ├── project_learning_roadmap.md                             # phase-by-phase project plan
│   ├── architecture.md                                         # final system design (diagrams, register map, timing)
│   ├── hps_integration_guide.md                                # practical Phase 7 build guide (Avalon-MM, Linux)
│   └── FPGA.md                                                 # how to run the simulation + the real Platform Designer/Quartus build
├── phase1/
│   ├── rtl/mac.sv          # INT8×INT8 -> INT32 multiply-accumulate unit
│   └── tb/mac_tb.sv        # self-checking testbench
├── phase2/
│   ├── rtl/pe.sv           # systolic Processing Element (mac.sv + a/b forwarding)
│   └── tb/pe_tb.sv
├── phase3/
│   ├── rtl/systolic_array_2x2.sv   # 4 hand-wired PEs, output-stationary
│   └── tb/systolic_array_2x2_tb.sv # includes the un-skewed-feed "Key Question" demo
├── phase4/
│   ├── rtl/systolic_array.sv       # parameterized N×N array via `generate` loops (default N=4)
│   └── tb/systolic_array_tb.sv     # reference-model (triple-loop GEMM) verification
├── phase5/
│   ├── rtl/activation_buffer.sv    # simple dual-port BRAM (M10K-inference pattern), 1-cycle read latency
│   ├── rtl/weight_buffer.sv        # same pattern, feeds the array's column (b_in) side
│   ├── rtl/output_buffer.sv        # same pattern, reversed direction + ACC_WIDTH (array writes, host reads)
│   ├── rtl/feed_controller.sv      # FSM: N row/col buffers -> skewed feed -> systolic_array -> drain -> output buffer
│   └── tb/                         # one self-checking testbench per module above
├── phase6/
│   ├── rtl/gemm_controller.sv      # tiles M_TILES x N_TILES x K_TILES, accumulates across K, drains once per output tile
│   └── tb/gemm_controller_tb.sv    # 8x8x8 GEMM via 4x4 tiles, checked against a full triple-loop reference model
├── phase7/
│   ├── rtl/gemm_accelerator.sv     # Avalon-MM slave wrapper around gemm_controller.sv (register map, 1-cycle read latency)
│   ├── tb/gemm_accelerator_tb.sv   # same 8x8x8 GEMM, driven entirely through avs_write/avs_read
│   ├── sw/gemm_test.c              # Linux /dev/mem host program -- cross-compiled + run on real DE1-SoC hardware, PASS
│   └── sw/devmem_mini.c            # minimal mmap()-based devmem replacement (board's console image ships neither)
├── phase8/
│   ├── rtl/bias_relu.sv               # bias add -> ReLU -> requantize (shift + saturate to INT8)
│   ├── rtl/quant_gemm_controller.sv   # gemm_controller.sv + bias buffer + bias_relu.sv = quantized linear layer
│   ├── rtl/quant_gemm_accelerator.sv  # Avalon-MM slave wrapper, adds BIAS_DATA window (2-cycle read latency)
│   ├── tb/                            # one self-checking testbench per module above
│   └── sw/quant_test.c                # Linux /dev/mem host program -- cross-compiled, not yet run on hardware
└── quartus_project/de1_soc_GHRD/   # real Quartus project: Terasic's GHRD + gemm_accelerator wired in via Platform Designer
    ├── ip/gemm_accelerator/gemm_accelerator_hw.tcl  # hand-written Platform Designer component definition
    ├── soc_system.qsys             # the GHRD system + gemm_accelerator, wired
    └── output_files/soc_system.sof # compiled bitstream (see docs/FPGA.md)
```

Each phase's RTL only depends on the phase(s) before it via plain module instantiation
(SystemVerilog has no class-style inheritance — reuse is composition, e.g. `pe.sv`
instantiates `mac.sv` as `mac_inst`).

---

## Design summary

- **Datapath:** INT8 (signed) operands, INT32 accumulation — sized for the worst case
  `(-128) * (-128) = 16384`, which needs more than 8 bits.
- **Array style:** output-stationary systolic array. `psum` stays resident in each PE;
  only the `A` (row-wise) and `B` (column-wise) operands move, one hop per cycle.
- **Skewed feeding:** row `i` of `A` must start `i` cycles late, column `j` of `B` must
  start `j` cycles late, so `PE[i][j]` always multiplies matching `(i,k)`/`(k,j)` pairs.
  Feeding everything on cycle 0 without skew only happens to work on the diagonal
  (`i == j`) — `phase3/tb/systolic_array_2x2_tb.sv` asserts this explicitly.
- **Verification pattern:** every testbench is self-checking (`PASS`/`FAIL` per assertion,
  `errors`/`checks` counters, a final `ALL N CHECKS PASSED` / `X/N CHECKS FAILED` summary,
  `$finish`). Phase 4 adds a triple-nested-loop GEMM reference model computed in the
  testbench and compared element-by-element against the hardware `psum` outputs, using a
  seeded `$random(seed)` for reproducible random test matrices.

See [`docs/architecture.md`](docs/architecture.md) for the full system diagram, register
map, and cycle-accurate timing table for the final 4×4 design.

---

## Building and simulating

RTL is verified with **Questa*-Intel FPGA Starter Edition**, bundled with Quartus Prime Lite
25.1 (`altera.com` downloads — installed at `C:\altera_lite\25.1std\questa_fse\win64\` on the
dev machine). It's free but does require its own no-cost license file from the Intel FPGA
Self Service Licensing Center, set via the `LM_LICENSE_FILE` environment variable — `vlog`
(compile) works without one, `vsim` (simulate) does not.

Compile and run a phase's testbench, e.g. Phase 4, from the project root:

```powershell
$VLIB = "C:\altera_lite\25.1std\questa_fse\win64\vlib.exe"
$VLOG = "C:\altera_lite\25.1std\questa_fse\win64\vlog.exe"
$VSIM = "C:\altera_lite\25.1std\questa_fse\win64\vsim.exe"

& $VLIB work
& $VLOG -sv phase4/rtl/systolic_array.sv phase2/rtl/pe.sv phase1/rtl/mac.sv phase4/tb/systolic_array_tb.sv
& $VSIM -c -do "run -all; quit" work.systolic_array_tb
```

Each phase's testbench instantiates only the RTL it and its dependencies need:

| Testbench | RTL dependencies |
|---|---|
| `phase1/tb/mac_tb.sv` | `phase1/rtl/mac.sv` |
| `phase2/tb/pe_tb.sv` | `phase2/rtl/pe.sv`, `phase1/rtl/mac.sv` |
| `phase3/tb/systolic_array_2x2_tb.sv` | `phase3/rtl/systolic_array_2x2.sv`, `phase2/rtl/pe.sv`, `phase1/rtl/mac.sv` |
| `phase4/tb/systolic_array_tb.sv` | `phase4/rtl/systolic_array.sv`, `phase2/rtl/pe.sv`, `phase1/rtl/mac.sv` |
| `phase5/tb/activation_buffer_tb.sv` | `phase5/rtl/activation_buffer.sv` |
| `phase5/tb/weight_buffer_tb.sv` | `phase5/rtl/weight_buffer.sv` |
| `phase5/tb/output_buffer_tb.sv` | `phase5/rtl/output_buffer.sv` |
| `phase5/tb/feed_controller_tb.sv` | `phase5/rtl/feed_controller.sv`, `phase5/rtl/activation_buffer.sv`, `phase5/rtl/weight_buffer.sv`, `phase5/rtl/output_buffer.sv`, `phase4/rtl/systolic_array.sv`, `phase2/rtl/pe.sv`, `phase1/rtl/mac.sv` |
| `phase6/tb/gemm_controller_tb.sv` | `phase6/rtl/gemm_controller.sv`, plus everything `feed_controller_tb.sv` depends on |
| `phase7/tb/gemm_accelerator_tb.sv` | `phase7/rtl/gemm_accelerator.sv`, plus everything `gemm_controller_tb.sv` depends on |
| `phase8/tb/bias_relu_tb.sv` | `phase8/rtl/bias_relu.sv` |
| `phase8/tb/quant_gemm_controller_tb.sv` | `phase8/rtl/quant_gemm_controller.sv`, `phase8/rtl/bias_relu.sv`, plus everything `gemm_controller_tb.sv` depends on |
| `phase8/tb/quant_gemm_accelerator_tb.sv` | `phase8/rtl/quant_gemm_accelerator.sv`, plus everything `quant_gemm_controller_tb.sv` depends on |

`-sv` enables SystemVerilog (IEEE 1800) parsing, required for `always_ff`, `logic`,
`typedef enum`, unpacked array ports, and `generate`/`genvar`.

**Icarus Verilog** (`iverilog -g2012 ...`/`vvp`) is a lighter free alternative if Questa's
license setup is inconvenient — the RTL and testbenches here don't use anything
Questa-specific, though only the Questa run above has actually been exercised.

---

## Documentation

- [**Learning roadmap**](docs/project_learning_roadmap.md) — the
  10-phase project plan this repo follows, with completion criteria for each phase.
- [**Architecture**](docs/architecture.md) — final system design: block diagram,
  operational flow, sequence diagrams, register map, and cycle-accurate 4×4 array timing.
- [**HPS↔FPGA integration guide**](docs/hps_integration_guide.md) — practical Phase 7
  build steps: `gemm_accelerator.sv` wrapper, Avalon-MM slave interface, Platform Designer
  wiring, and the staged `/dev/mem` → UIO → kernel-driver Linux software path.
- [**FPGA.md**](docs/FPGA.md) — how to run the RTL simulation day-to-day, plus a full account
  of the real Platform Designer/Quartus hardware build (the WSL1 requirement for `Generate
  HDL`, the hand-written IP component workaround, and what every compilation report file
  — `.map.summary`, `.fit.summary`, `.sta.summary`, `.asm.rpt` — actually means).
