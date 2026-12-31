# DE1-SoC Tiny Edge AI Accelerator — Project-Based Learning Roadmap

## Project Goal

Build a **Tiny INT8 Edge AI Accelerator** on the Terasic DE1-SoC, progressing from a single MAC unit to a complete ARM-controlled FPGA accelerator.

```text
                   DE1-SoC
┌────────────────────────────────────────────┐
│ ARM Cortex-A9 / Linux                      │
│   C application                            │
│        │                                   │
│        │ HPS-FPGA Bridge                   │
│        ▼                                   │
│ Control Registers                          │
│   ├── start                                │
│   ├── matrix size                          │
│   └── done                                 │
│                                            │
│ FPGA Fabric                                │
│   Input Buffer                             │
│        ↓                                   │
│   4×4 Systolic Array                       │
│   [PE]→[PE]→[PE]→[PE]                     │
│    ↓    ↓    ↓    ↓                       │
│   [PE]→[PE]→[PE]→[PE]                     │
│    ↓    ↓    ↓    ↓                       │
│   [PE]→[PE]→[PE]→[PE]                     │
│    ↓    ↓    ↓    ↓                       │
│   [PE]→[PE]→[PE]→[PE]                     │
│        ↓                                   │
│   Output Buffer                            │
└────────────────────────────────────────────┘
```

The goal is to learn AI accelerator architecture by building each required component as a small project rather than studying all of the theory first.

---

## Phase 0 — FPGA Toolchain Bring-Up

### Mini Project
**DE1-SoC FPGA Hello World**

Start with:

```text
Switch → FPGA RTL → LED
```

Then implement:

```text
Counter → LED
```

### Learn
- SystemVerilog project structure
- Quartus compilation flow
- Pin assignment
- FPGA programming
- Clocked sequential logic

### Completion Criteria
- SW0 controls LED0.
- A hardware counter makes another LED blink.
- You can compile and program the DE1-SoC successfully.

### What I Learned (in practice)
- The Quartus flow is: write RTL → synthesis → place & route → generate a
  programming file → program the FPGA over JTAG (USB-Blaster). Each stage
  can fail independently (a synthesis error is not the same as a timing
  failure at place & route), so "it compiled" and "it's correct on
  hardware" are two different milestones.
- Pin assignment maps your module's port names to physical package pins
  via the board's pin-out (the DE1-SoC's own reference manual/QSF file) —
  get this wrong and the design still compiles, it just doesn't do
  anything sensible on the actual board.
- A hardware counter driving a blinking LED is the "hello world" of
  clocked sequential logic: an `always_ff` register that increments every
  clock edge, with a high bit of the counter wired to the LED so the
  blink rate is slow enough for a human to see (the FPGA clock is way too
  fast to blink an LED directly off bit 0).

---

## Phase 1 — INT8 MAC Unit

### Mini Project
**INT8 Multiply-Accumulate Unit**

Implement:

\[
psum \leftarrow psum + A \times B
\]

Suggested interface:

```systemverilog
module mac (
    input  logic clk,
    input  logic signed [7:0] a,
    input  logic signed [7:0] b,
    output logic signed [31:0] psum
);
```

### Test

```text
1 × 4
2 × 5
3 × 6

Expected:
4 + 10 + 18 = 32
```

### Learn
- INT8 and INT32 arithmetic
- Signed arithmetic
- MAC operations
- FPGA DSP blocks
- Overflow
- Sequential vs. combinational logic

### Hardware Investigation
Use Quartus reports to determine whether multiplication is mapped onto a Cyclone V DSP block.

### Completion Criteria
- Testbench returns `32`.
- Negative signed values are tested correctly.
- You understand the synthesis resource usage.

### What I Learned (in practice)
- **What a MAC is:** a Multiply-Accumulate unit — one arithmetic primitive,
  `psum <= psum + a*b`, computed every cycle it's enabled. Every PE, and
  eventually every neural-network linear layer, reduces to repeating this
  one operation. See `phase1/rtl/mac.sv`.
- **Why the accumulator is INT32 for INT8 operands:** the worst-case
  product is `(-128) * (-128) = 16384`, which needs more than 8 bits. The
  product itself is sized `2*DATA_WIDTH` bits (16 for INT8) so the
  multiply never truncates, and the running sum is sized wider still
  (32 bits) so it can accumulate many terms (a whole GEMM reduction
  dimension) without overflowing.
- **`clear` beats `en`:** in the `always_ff` if/else chain, `clear` is
  checked before `en`, so a caller can start a fresh accumulation the same
  cycle it requests one, instead of needing an extra idle cycle first.
- **Async reset vs. sync clear:** `rst_n` is asynchronous (`posedge clk or
  negedge rst_n` in the sensitivity list) — it forces `psum` to 0
  immediately, not on a clock edge. `clear` is synchronous — it only takes
  effect *at* the next clock edge, like every other normal register
  update. Mixing these up is an easy way to introduce a bug that only
  shows up under specific reset timing.
- **Combinational vs. sequential:** `product = a * b` is a plain `assign`
  (combinational, no clock); only `psum` is a real register. Not
  everything in a "clocked" module needs its own flip-flop.

---

## Phase 2 — Processing Element (PE)

### Mini Project
**Systolic Processing Element**

Turn the MAC into a PE:

```text
             B in
               ↓
          ┌─────────┐
A in ───→ │   PE    │ ───→ A out
          │ A × B   │
          │   +     │
          │  PSum   │
          └────┬────┘
               ↓
             B out
```

Core behavior:

```systemverilog
a_out <= a_in;
b_out <= b_in;
psum  <= psum + a_in * b_in;
```

### Learn
- Processing elements
- Pipeline registers
- Partial sums
- Data forwarding
- Cycle-by-cycle data movement

### Completion Criteria
Verify both computation and movement:

```text
Cycle 1:
a_in = 5

Cycle 2:
a_out = 5
```

### What I Learned (in practice)
- **What a PE is:** a Processing Element = a MAC (Phase 1) plus two
  pipeline registers, `a_out`/`b_out`, that forward operands to the next
  PE one cycle later. That's the entire difference between a lone MAC and
  a building block you can tile into an array. See `phase2/rtl/pe.sv`.
- **The one rule that makes a systolic array work:** forwarding
  (`a_out <= a_in`, `b_out <= b_in`) happens *unconditionally* every
  cycle — even when `en=0` or `clear=1`. Only the local accumulate
  (`psum`) is gated by `en`/`clear`. This is the "conveyor belt never
  stops" property: if forwarding paused whenever a PE's own accumulate
  paused, the whole array's timing would fall apart, because neighbors
  are relying on a steady one-hop-per-cycle delivery schedule.
- **Why this separation matters concretely:** it's what lets `clear`
  zero one PE's `psum` for a new output tile without disrupting operands
  that are already mid-flight to its downstream neighbors — clearing
  never has to "wait" for the pipeline to drain first.
- **The one-cycle hop is the whole basis of skewing (next phase):**
  `a_in` appearing on `a_out` exactly one clock cycle later is a small
  fact about one PE, but it's the entire reason Phase 3's skewed feeding
  scheme works out to whole-number cycle offsets per row/column.

---

## Phase 3 — 2×2 Systolic Array

### Mini Project
**2×2 Systolic Matrix Multiplier**

```text
          B0      B1
           ↓       ↓

A0 →     [PE] → [PE]
           ↓       ↓
A1 →     [PE] → [PE]
```

Test:

\[
A=
\begin{bmatrix}
1&2\\
3&4
\end{bmatrix}
\]

\[
B=
\begin{bmatrix}
5&6\\
7&8
\end{bmatrix}
\]

Expected:

\[
C=
\begin{bmatrix}
19&22\\
43&50
\end{bmatrix}
\]

### Learn
- Systolic dataflow
- Input skewing
- Pipeline latency
- PE-to-PE communication
- Output-stationary accumulation

### Key Question
Understand why feeding all matrix elements into the array simultaneously does **not** automatically produce the correct result.

### Completion Criteria
- All four outputs match the software/reference calculation.
- You can explain how A and B move through the array clock by clock.

### What I Learned (in practice)
- **Systolic dataflow, concretely:** every PE only ever talks to its
  immediate neighbors (left/right for A, top/bottom for B). No PE has
  wiring to the whole array. That's what makes systolic arrays scale
  physically — short, local wires and a high achievable clock frequency —
  instead of needing an all-to-all crossbar the way a naive "broadcast
  everything to everyone" design would.
- **Output-stationary:** `psum` lives inside each PE and never moves;
  only the `A`/`B` operands move, one hop per cycle. This is why the
  array can accumulate a whole reduction (many `k` terms) without ever
  needing to read back or re-inject a partial sum from outside.
- **Why skewing isn't optional — the "Key Question":** `PE[i][j]` must
  receive `A[i][k]` and `B[k][j]` on the *same* cycle, for every `k`.
  Because `A` takes `j` hops to reach column `j` and `B` takes `i` hops
  to reach row `i`, feeding every row/column starting at cycle 0 only
  lines up correctly on the diagonal (`i == j`), where the hop-count
  mismatch happens to cancel out. Every off-diagonal PE silently
  multiplies mismatched `(i,k)`/`(k,j)` pairs and produces a wrong answer
  that still "looks like a number" — nothing crashes, nothing errors,
  it's just quietly incorrect. `phase3/tb/systolic_array_2x2_tb.sv`'s
  Test 2 demonstrates exactly this by turning skewing off on purpose.
  This is the single most important non-obvious idea in the whole
  systolic-array design: the skew isn't a minor timing tweak, it's the
  mechanism that makes correctness possible at all.
- **The skew formula:** row `i` of `A` starts `i` cycles late; column `j`
  of `B` starts `j` cycles late. This one formula is what Phase 4
  generalizes to `N×N`, what Phase 5's `feed_controller.sv` reproduces in
  hardware, and what every later phase's timing math is built on.

---

## Phase 4 — 4×4 Systolic Array

### Mini Project
**4×4 INT8 Systolic GEMM Engine**

```text
      [PE][PE][PE][PE]
       ↓   ↓   ↓   ↓
      [PE][PE][PE][PE]
       ↓   ↓   ↓   ↓
      [PE][PE][PE][PE]
       ↓   ↓   ↓   ↓
      [PE][PE][PE][PE]
```

Implement a parameterized PE array using SystemVerilog `generate` loops.

### Verification Strategy

First test:

\[
A \times I = A
\]

Then test random matrices.

Create a reference model in the testbench:

```systemverilog
for (i = 0; i < 4; i++)
    for (j = 0; j < 4; j++)
        for (k = 0; k < 4; k++)
            expected[i][j] += A[i][k] * B[k][j];
```

Compare:

```text
Hardware result
      vs.
Reference result
```

### Learn
- Parameterized RTL
- Generate loops
- Array wiring
- Systolic timing
- Verification methodology

### Completion Criteria
All 16 outputs pass multiple deterministic and random test cases.

### What I Learned (in practice)
- **`generate`/`genvar` loops** build an array of `N×N` PE instances at
  compile time from a parameter, instead of hand-wiring every instance
  the way Phase 3 did for the fixed 2×2 case. This is *the* mechanism
  that lets the same RTL module (`phase4/rtl/systolic_array.sv`) become a
  2×2, 4×4, or 8×8 array just by changing a parameter.
- **Verification methodology has to scale with the design:** hand-computing
  expected values (fine for 2×2) doesn't scale to 4×4 or larger. The fix
  is a **reference model inside the testbench** — a plain triple-nested-loop
  GEMM computed behaviorally in SystemVerilog — compared element-by-element
  against the hardware's `psum` outputs. This scales to any array size and
  catches errors that hand-calculation would miss or get wrong itself.
- **Seeded `$random(seed)`** gives reproducible "random" test matrices —
  the same seed always produces the same sequence, so a failing test can
  be re-run and debugged deterministically instead of chasing a
  vanishing intermittent failure.
- **Fill latency is `2N-1` cycles, not `N` and not `N²`:** the last PE
  needs its final operand pair to travel the full width/height of the
  array first. Total latency per tile is dominated by this pipeline
  depth (roughly `2N` cycles), not by the `N²` MAC count — this is the
  actual throughput argument for systolic arrays over a naive
  nested-loop hardware GEMM.

---

## Phase 5 — On-Chip Memory and Buffering

### Mini Project
**BRAM-Fed GEMM Accelerator**

Move from:

```text
Testbench
   ↓
A/B
   ↓
Systolic Array
```

to:

```text
             DDR
              ↓
         Input Buffer
              ↓
       ┌────────────┐
       │  Systolic  │
       │   Array    │
       └────────────┘
              ↓
        Output Buffer
              ↓
             DDR
```

Add:
- Activation buffer
- Weight buffer
- Output buffer

Use Cyclone V on-chip memory where appropriate.

### Learn
- BRAM / SRAM
- DDR
- Memory hierarchy
- Bandwidth
- Latency
- Data reuse

### Key Principle

> Keep frequently reused data close to the PE array instead of repeatedly fetching it from external DDR.

### What I Learned (in practice)

This phase was the first one actually run on a real simulator
(Questa*-Intel FPGA Starter Edition), and it's where most of the hard-won
lessons live.

- **What BRAM/M10K is:** Cyclone V's on-chip memory hard block. Limited
  capacity compared to DDR, but 1-cycle read latency and effectively free
  bandwidth for the PE array, since nothing has to leave the chip.
- **Two non-negotiable rules to get Quartus to actually infer an M10K
  block** (instead of quietly building the "memory" out of ordinary
  logic/flip-flops, wasting resources): (1) **no reset** on the memory
  array or its registered read output — M10K's inference template has no
  async clear there; (2) the read path must be **registered**
  (`rdata <= mem[raddr]`), not combinational (`assign rdata = mem[raddr]`)
  — that register *is* the 1 cycle of read latency, not an optional
  extra pipeline stage. See `phase5/rtl/activation_buffer.sv`'s header
  comment.
- **Simple dual-port is enough here:** one write-only port (host/DMA
  fills the buffer) and one read-only port (the array streams from it).
  M10K supports full true-dual-port too, but this design never needed
  both ports to read and write.
- **Why N row buffers + N column buffers, not one shared buffer:** the
  array needs N elements *simultaneously* every cycle (one per row for A,
  one per column for B), each at a different point in its own skewed
  sequence. A single-port BRAM can only serve one address per cycle — so
  one shared buffer physically cannot supply N different rows' data in
  the same cycle. This is a hardware constraint, not a style choice; it's
  also why real systolic accelerators feed each row/column from its own
  local buffer or FIFO instead of one central RAM.
- **Buffer read latency has to be compensated in the feed schedule:** the
  Phase 3/4 testbenches fed `a_in`/`b_in` with zero latency (direct
  assignment). A real buffer adds 1 cycle, so `phase5/rtl/feed_controller.sv`
  issues each buffer's read address *one cycle earlier* than the array
  cycle that will actually consume it. And whenever a row/column has no
  valid element for the current cycle (outside its skew window), the
  controller must explicitly force `a_in`/`b_in` to 0 — an unread
  buffer's `rdata` just holds whatever it last held (or is undefined on
  real hardware), it does not automatically become a clean zero.
- **The most valuable lesson of this whole phase — a same-edge NBA race:**
  reading a signal immediately after `@(posedge clk)`, when that same
  signal is updated by a non-blocking assignment triggered by *that same
  edge*, is a race condition. The SystemVerilog language standard does
  not guarantee a testbench resumes execution after the DUT's own
  `always_ff` has flushed its update for that edge — both are competing
  processes woken by the identical event. The fix is a small settle delay
  (`#1`) after the edge, before reading. This bug hit **four separate
  testbenches** (`pe_tb`, `systolic_array_2x2_tb`/`systolic_array_tb`,
  `activation_buffer_tb`, `feed_controller_tb`) before it was found —
  and in the array testbenches, it only ever showed up on the *deepest*
  PE (the one whose result becomes valid on the exact last simulated
  edge), which is what made it look at first like a design bug instead of
  a testbench timing bug. `feed_controller_tb` hit the same race a second
  way: polling a `done` status flag instead of reading a data port — the
  pattern to watch for is always "check something immediately after
  `@(posedge clk)`, with no cycle to spare."
- **Hand-tracing and simulation catch different classes of bugs:** all of
  Phases 1–4's RTL was hand-traced cycle-by-cycle and looked correct for
  a long time — hand-tracing is good at catching *conceptual* errors
  (wrong formula, wrong wiring). It cannot catch a *procedural
  simulation-timing* bug like the race above; only actually running a
  simulator does. Don't trust "I traced it by hand and it's right" as
  equivalent to "a simulator confirmed it."
- **FSM design for a hardware controller** (`feed_controller.sv`):
  `IDLE → CLR → COMPUTE → DRAIN → DONE`. `CLR` zeroes every PE's `psum`
  for one cycle. `COMPUTE` runs the (latency-compensated) skewed feed.
  `DRAIN` matters because the array's `N²` `psum` values all become valid
  *simultaneously*, but a single BRAM write port can only take one
  address per cycle — so draining means walking a counter through all
  `N²` results, one write per cycle, into the output buffer. `DONE` holds
  until the next `start` pulse loops back to `CLR`, matching the
  register-mapped `CONTROL.START`/`STATUS.DONE` handshake Phase 7 will
  expose to Linux.

---

## Phase 6 — Tiled GEMM

### Mini Project
**Larger Matrix Multiplication with a Small Systolic Array**

A 4×4 array should eventually calculate matrices much larger than 4×4.

For example:

```text
64×64 Matrix
┌────┬────┬────┬────┐
│4×4 │4×4 │4×4 │ ...│
├────┼────┼────┼────┤
│4×4 │4×4 │4×4 │ ...│
├────┼────┼────┼────┤
│... │... │... │ ...│
└────┴────┴────┴────┘
```

### Learn
- Tiling
- Loop blocking
- Data reuse
- Partial-sum accumulation across tiles
- Buffer scheduling

### Completion Criteria
The accelerator can compute matrices larger than the physical PE array.

### What I Learned (in practice)

- **The three-loop mental model, concretely:** an `M×N×K` GEMM becomes
  `(M/N_tile) × (N/N_tile) × (K/N_tile)` tile-passes. The outer two loops
  (which output tile) pick *where* the result goes; the inner loop (which
  K-slice) picks *what gets accumulated* into that same output tile before
  it's finished. `phase6/rtl/gemm_controller.sv`'s `m_tile`/`n_tile`/
  `k_tile` counters are exactly this triple loop, implemented as an FSM
  instead of software.
- **Partial-sum accumulation is a hardware feature, not a given:**
  Phase 5's `feed_controller.sv` always cleared `psum` before every pass
  and always drained after. Tiling needed two new control inputs,
  `accumulate` (skip the clear — keep summing onto the previous k-tile's
  result) and `last_k` (only drain once the *last* k-tile has landed).
  Getting this distinction right is the entire point of the phase: every
  k-tile pass for the same output tile must add, not overwrite, and nothing
  should touch the output buffer until the very last one.
- **Control plane vs. data plane, in miniature:** `gemm_controller.sv`
  never touches a single data value — it only decides *which* tile comes
  next and *whether* to clear/drain, exposing that decision as
  `m_tile`/`n_tile`/`k_tile` outputs plus a `load_req`/`load_done`
  handshake. Actually moving the sub-matrix data into the row/col buffers
  is the caller's job (a testbench today, DMA once Phase 7 lands). This
  split — one module schedules, another moves data — is exactly the
  control-plane/data-plane separation `docs/hps_integration_guide.md`
  describes for the real HPS↔FPGA interface, just appearing one phase
  early in miniature.
- **A real bug, not a testbench artifact this time:** chaining two
  handshake FSMs (`gemm_controller` waiting on `feed_controller`'s `done`)
  introduced a genuine RTL design bug, not a simulation-only race like
  Phase 5's: checking a sub-module's `done` in the very same cycle you
  assert its `start` can catch a `done` still high from the *previous*
  pass, because that sub-module needs one cycle after seeing `start` to
  clear its own `done`. The fix — gating `done` combinationally with
  `!start` (`assign done = done_reg && !start;`) — is a general pattern
  worth remembering for *any* two-FSM start/done handshake, including the
  real Avalon-MM control/status registers Phase 7 will add.
- **Verification methodology scales the same way the design does:** the
  reference model is still a plain triple-loop GEMM (same as Phase 4),
  just computed over the *full* un-tiled matrix dimensions and compared
  against results assembled tile-by-tile — proof that tiling is purely an
  implementation strategy for reusing a small array, not a change to what
  answer is actually being computed.

---

## Phase 7 — ARM Cortex-A9 to FPGA Control

### Mini Project
**Hardware/Software Co-Designed GEMM Accelerator**

Move from simulation-driven control to:

```text
ARM Cortex-A9
      │
      │ HPS-FPGA Bridge
      ↓
FPGA Accelerator
```

Example control registers:

```text
0x00 CONTROL
     bit 0 = start

0x04 STATUS
     bit 0 = done

0x08 M
0x0C N
0x10 K
```

Linux-side software:

```cpp
write_reg(CONTROL, START);

while (!(read_reg(STATUS) & DONE));

printf("GEMM complete\n");
```

### Learn
- Memory-mapped I/O
- Avalon / HPS-FPGA bridge
- Control/status registers
- Embedded Linux
- Hardware/software co-design

### Completion Criteria
A Linux application running on the ARM Cortex-A9 can start the accelerator, wait for completion, and retrieve results.

### What I Learned (in practice)

**Complete, and verified on real hardware, not just in simulation.** The Avalon-MM register
interface (`phase7/rtl/gemm_accelerator.sv`) is written and verified in simulation (373/373
checks, including `phase7/tb/gemm_accelerator_tb.sv` driving the whole thing through
`avs_write`/`avs_read` the way a real HPS bridge would) — and now *also* proven end to end on
real silicon: `gemm_accelerator` is wired into Platform Designer, `Generate HDL` and a full
Quartus compile succeed, the board is programmed, Linux boots from an SD card, and
`phase7/sw/gemm_test.c` — cross-compiled for ARM and run for real — computes a full 8×8×8 GEMM
entirely through `/dev/mem`, printing a result that matches a software-computed reference
element-by-element: `PASS` (see [FPGA.md](FPGA.md) Part 5 for the full build-and-bring-up log,
Part 5.7 for the passing run). The Phase 7 completion criterion — a Linux application on the
ARM Cortex-A9 starting the accelerator, waiting for completion, and retrieving correct results
— is met. The lessons below include real hands-on-the-board lessons (UART chip identification,
Quartus GUI vs. CLI, three stacked `/dev/mem` gotchas, FPGA configuration volatility across
reboots), not just RTL design or GUI-wiring ones.

- **Memory-mapped I/O is a shared fiction:** the ARM-side C program
  doesn't know it's talking to custom logic — as far as it's concerned,
  it's just reading and writing a range of memory addresses. `volatile`
  on the pointer (`volatile uint32_t *accel`) is not optional: without
  it, the compiler is free to cache a previously-read value and never
  re-issue the load, silently turning a `while (!(status & DONE));` poll
  loop into an infinite loop that reads hardware exactly once.
- **Avalon-MM, not raw AXI:** the HPS itself speaks AXI, but Platform
  Designer's IP ecosystem is built around the simpler Avalon-MM interface
  (`write`/`read`/`address`/`writedata`/`readdata`, no burst/ID
  machinery) and generates the AXI↔Avalon-MM bridge automatically. Writing
  RTL against Avalon-MM instead of hand-rolling AXI is the entire point
  of "let Platform Designer do the translation."
- **Read latency is a real, declared hardware parameter, not just a
  simulation detail:** `STATUS`/`TILE_INFO` are plain combinational reads
  (0-cycle), but `OUT_DATA` comes from a BRAM with its own 1-cycle
  registered read latency (same reason as every buffer in Phase 5).
  Avalon-MM slaves declare *one* fixed read latency for their whole
  address range — they can't mix per-address latencies — so
  `gemm_accelerator.sv` adds one explicit register stage to the
  0-latency registers specifically to make the *entire* interface
  uniformly 1-cycle. Platform Designer has a literal "Read Latency" field
  for this; getting it wrong (leaving it at the tool's default) produces
  exactly the "reads are always one step behind" symptom that shows up
  as a race in simulation but as silently-wrong hardware behavior on a
  real board, since there's no simulator to catch it after the fact.
- **CONTROL/STATUS register convention:** `CONTROL` is write-only,
  one-shot pulses (`start`/`load_done`/`tile_ack` — write 1, it takes
  effect and clears itself, no manual "clear the bit" step); `STATUS` is
  read-only level flags (`done`/`load_req`/`tile_done`). This
  write-to-trigger / read-to-observe split is close to universal across
  memory-mapped hardware controllers, not specific to this project.
- **Hardware/software co-design's real difficulty is keeping two
  descriptions of the same contract in sync:** the register addresses and
  bit meanings exist twice — once as `localparam`s in
  `gemm_accelerator.sv`, once as `#define`s in `gemm_test.c` — and
  nothing forces them to agree. A single mismatched bit position doesn't
  crash or error; it just quietly hangs or computes garbage. Writing the
  C-side constants to visibly mirror the RTL's register map (same names,
  same offsets, side-by-side comments) is a deliberate defense against
  this, not a style preference.
- **Staged privilege escalation on the Linux side:** `/dev/mem` + `mmap()`
  is the simplest possible access path — and the least safe, since it
  exposes all of physical memory to the process. UIO scopes that down to
  a named region; a kernel driver scopes it down further still to an
  `ioctl` interface. Starting with `/dev/mem` isn't sloppy — it's
  deliberately deferring that hardening until the basic register protocol
  is proven to work at all.
- **When a GUI wizard's drag-and-drop doesn't work, hand-writing its output
  file is a legitimate fallback, not a hack:** Platform Designer's
  Component Editor wizard couldn't move `rst_n` out of the auto-detected
  Avalon slave interface grouping via drag-and-drop in this environment.
  The fix was writing the component's `_hw.tcl` definition directly — it's
  the exact same file format the wizard would have generated, just typed
  by hand using Platform Designer's own Tcl API (`add_interface`,
  `set_interface_property`, ...). Knowing a GUI tool's output format well
  enough to write it directly is what makes a stuck wizard step a
  five-minute detour instead of a dead end.
- **"Read Latency" isn't a simulation nicety, it's a Platform Designer field
  you set by hand:** the uniform-1-cycle-read-latency design decided on
  during Phase 7 RTL work turned into one literal Tcl line,
  `set_interface_property avalon_slave_0 readLatency 1`, in the hand-written
  component file — getting this number wrong silently produces
  off-by-one-cycle reads on real hardware with no simulator around to catch
  it.
- **A vendor toolchain step can require a specific, non-default piece of
  infrastructure with no obvious connection to the design itself:**
  regenerating the HPS SDRAM sequencer during `Generate HDL` required WSL —
  and specifically **WSL1, not WSL2** (a Quartus/Nios II limitation dating
  back to v19.1/19.2, still present in 25.1) — plus manually enabling the
  legacy "Windows Subsystem for Linux" optional Windows component before
  `wsl --install` would even report WSL1 as supported. None of this has
  anything to do with the RTL or the register map; it's purely "does this
  specific vendor build step have its non-obvious host dependency met."
  See [FPGA.md §2.4](FPGA.md#24-generate-hdl--and-the-wsl1-requirement) for
  the exact sequence.
- **A tool's own scripts can have bugs that look like environment
  misconfiguration:** even with WSL1 correctly installed, `Generate HDL`
  failed with `Command 'wsl' not found` reported *from inside* the WSL
  Ubuntu shell itself — because Intel's own Nios II Command Shell scripts
  call `wsl` without the `.exe` extension, and WSL's Windows-interop PATH
  only resolves exact filenames. A one-line symlink
  (`ln -s /mnt/c/Windows/System32/wsl.exe /usr/local/bin/wsl`) fixed it.
  The lesson: when an error message describes something that shouldn't
  make sense given what you just verified is installed, suspect the
  vendor's script over your own setup and go looking for exactly that kind
  of mismatch.
- **Resource-utilization numbers in a Fitter report are a real correctness
  check, not just a capacity gauge:** the compiled design uses exactly
  16/87 DSP blocks — matching the 16 PEs (`4×4`) in the default-size
  systolic array one-for-one, since each `mac.sv` instance does one
  hardware multiply. If that number had come out higher, it would mean
  synthesis fell back to ALM-based multiplication somewhere instead of
  using the hardened DSP multipliers — a real red flag hiding in a summary
  report that's easy to skim past. See
  [FPGA.md, Part 3](FPGA.md#part-3--what-each-quartus-compilation-report-means) for
  how to read every field in these reports.
- **Compilation succeeding doesn't mean the board is ready to boot:** the
  Assembler stage raised a specific, non-cosmetic warning (11713) that
  adding `gemm_accelerator` changed the HPS's FPGA-fabric configuration and
  the HPS Preloader (first-stage bootloader, runs before Linux) needs
  regenerating from the handoff files as a result — a step easy to miss
  since the compile itself reports success either way. (In practice this
  particular warning turned out to be conservative: since the change only
  added a new Avalon-MM slave on an already-existing bridge without
  touching the HPS component's own pin-mux/clock settings, the board
  booted and the bridge worked fine against the stock Preloader — but the
  warning was still the right thing to take seriously until proven
  otherwise, not something to reflexively dismiss.)
- **A board's onboard USB-UART chip is not a safe thing to assume:**
  guessed FTDI first (a very common chip for this purpose) and installed
  the wrong driver, wasting a round of troubleshooting on "why won't this
  possibly-right driver bind." The actual, checkable answer was one click
  away the whole time: Device Manager → the unrecognized device →
  Properties → Details → Hardware Ids, where `USB\VID_10C4` identified a
  Silicon Labs CP2105 immediately (`VID_0403` would have confirmed FTDI).
  General lesson: a hardware ID string is ground truth: check it before
  installing a driver on a guess, not after the guess fails.
- **A GUI tool failing with no visible error is a signal to reach for the
  equivalent CLI tool, not to keep clicking around the GUI:** Quartus
  Programmer's GUI reported a bare "(Failed)" with no diagnostic text
  anywhere in the window, reproducibly, even after fixing an actual root
  cause (a JTAG-chain device mismatch from `Auto Detect`). The
  command-line `quartus_pgm` succeeded immediately against the exact same
  file and cable, with full diagnostic output the whole way. Most Quartus
  GUI tools have a CLI equivalent for exactly this reason — it's a more
  reliable debugging path, not just an automation convenience.
- **FPGA fabric configuration is volatile and survives less than it looks
  like it should:** even a plain `reboot` from within Linux (not a full
  power cycle) turned out to be enough to lose the FPGA's programmed
  configuration on this board. After any HPS reset, re-verify (or just
  re-run) the JTAG programming step rather than assuming the fabric is
  still in the state it was left in.
- **`/dev/mem` access from embedded Linux can fail for three unrelated
  reasons stacked on top of each other, and each one hides the next:**
  (1) `STRICT_DEVMEM` blocks arbitrary physical-address access by default
  — fixed with the `iomem=relaxed` kernel boot parameter; (2) a U-Boot
  boot script (`mmcboot`, called from `bootcmd`) can silently *rebuild*
  `bootargs` from scratch every boot, discarding a value set by hand with
  `setenv bootargs ...; saveenv` — the fix is editing whatever actually
  constructs the string, found by reading `printenv`'s full dump, not the
  variable that looks like the obvious knob; (3) even with both of those
  fixed, plain `read()`/`write()`-based tools (`dd`, `cat`) still can't
  reach MMIO/peripheral physical addresses on ARM Linux — only `mmap()`
  can, which is a different kernel code path entirely
  (`xlate_dev_mem_ptr`). This is the actual reason tools like
  `devmem`/`devmem2` exist and specifically use `mmap()` rather than file
  I/O. Each of these three produced the exact same symptom (`Bad
  address`), so they had to be diagnosed and fixed one at a time, in
  sequence, each masking the next until cleared.
- **A minimal embedded rootfs doesn't owe you FHS conventions:** this
  image's root user's home directory was `/home/root`, not `/root` (which
  didn't exist at all) — confirmed by `ls -la /` and `$HOME`/`pwd` after
  login, not assumed from habit. A `cp`/`chmod` failing with "no such
  file or directory" against a path that "should" exist is worth
  double-checking against reality before assuming the copy itself is
  broken.
- **A device without a compiler is still reachable — cross-compile on the
  host, statically link, transfer the binary:** this board's minimal
  console image had no `gcc`, no `python3`, and no `devmem` binary or
  BusyBox applet. Rather than switching to a heavier Linux image (whose
  own package repositories, being over a decade old, were more likely to
  be dead than to actually solve anything), cross-compiling a ~40-line
  `mmap()`-based tool on the host (`arm-linux-gnueabihf-gcc -static`) and
  moving the resulting binary onto the board's SD card sidestepped the
  problem entirely — `-static` matters here specifically because it
  avoids needing the cross-compiler's bundled libc to match whatever
  ancient libc the target rootfs actually ships.

---

## Phase 8 — Turn GEMM into Edge AI

### Mini Project
**Tiny Neural Network Accelerator**

Start with a linear layer:

\[
Y = XW + b
\]

Architecture:

```text
Input
  ↓
FPGA GEMM
  ↓
Bias
  ↓
ReLU
  ↓
Output
```

A possible first workload is a small MNIST classifier:

```text
784
 ↓
Linear 784 → 128
 ↓
ReLU
 ↓
Linear 128 → 10
 ↓
Classification
```

The ARM processor can handle:
- Input loading
- Model control
- Weight management
- Output interpretation

The FPGA handles:
- INT8 GEMM
- Bias addition
- Activation functions

### Learn
- Quantized inference
- Linear layers
- ReLU
- Model-to-hardware mapping
- Edge AI inference

---

## Phase 9 — Performance Analysis and Optimization

### Mini Project
**CPU vs. FPGA Accelerator Benchmark**

Compare ARM CPU GEMM against FPGA GEMM.

Measure:

| Metric | ARM CPU | FPGA |
|---|---:|---:|
| Latency | | |
| Throughput | | |
| GOPS | | |
| DSP usage | — | |
| BRAM usage | — | |
| LUT usage | — | |
| Fmax | — | |
| Power | | |
| GOPS/W | | |

Then compare array sizes:

```text
2×2
 ↓
4×4
 ↓
8×8
```

Investigate whether increasing PE count always increases performance.

Potential bottlenecks include:
- Memory bandwidth
- BRAM capacity
- DSP count
- Routing congestion
- Fmax degradation
- PE utilization

---

## Suggested 12-Week Schedule

| Week | Goal |
|---|---|
| 1 | DE1-SoC + Quartus bring-up |
| 2 | INT8 MAC |
| 3 | Processing Element |
| 4 | 2×2 Systolic Array |
| 5 | 4×4 Systolic Array |
| 6 | BRAM + Memory Hierarchy |
| 7 | Tiling + Larger GEMM |
| 8 | ARM ↔ FPGA Communication |
| 9 | Linear Layer + ReLU |
| 10 | Tiny Neural Network |
| 11 | Benchmarking |
| 12 | Optimization + Final Report |

---

## Paper Reading Order

Do not read all accelerator papers before building the hardware. Read each topic when the project reaches the point where the concept becomes necessary.

### Phases 1–4
Read the systolic-array and matrix-multiplication sections of the Google TPU paper:

**Norman P. Jouppi et al., _In-Datacenter Performance Analysis of a Tensor Processing Unit_, ISCA 2017.**

Focus on:
- Matrix Multiply Unit
- Systolic execution
- MAC parallelism
- Throughput

### Phases 5–6
Read:

**Yu-Hsin Chen et al., _Eyeriss: An Energy-Efficient Reconfigurable Accelerator for Deep Convolutional Neural Networks_, IEEE JSSC 2017.**

Focus on:
- PE architecture
- Memory hierarchy
- Data reuse
- Dataflow
- Row-stationary dataflow

### Phase 7
Read the DE1-SoC documentation related to:
- HPS
- FPGA bridges
- Avalon memory-mapped interfaces
- On-chip RAM
- Linux-to-FPGA access

### Phase 8
Study:
- INT8 quantization
- Quantized linear layers
- Neural-network inference mapping
- Basic accelerator runtime design

---

## Final Project Architecture

```text
                ARM Cortex-A9
                Embedded Linux
                     │
               Application
                     │
              HPS-FPGA Bridge
                     │
              Control Registers
                     │
                     ▼
              GEMM Controller
                     │
       ┌─────────────┴─────────────┐
       │                           │
Activation Buffer             Weight Buffer
       │                           │
       └─────────────┬─────────────┘
                     ▼
             4×4 Systolic Array
             ┌───────────────┐
             │ PE PE PE PE   │
             │ PE PE PE PE   │
             │ PE PE PE PE   │
             │ PE PE PE PE   │
             └───────┬───────┘
                     │
                 Accumulator
                     │
                  Bias/ReLU
                     │
                Output Buffer
                     │
                    ARM
```

---

## Final Portfolio Goal

By the end of the project, you should be able to describe the work as:

> **Designed and implemented an INT8 edge-AI accelerator on an Intel Cyclone V SoC FPGA, featuring a parameterized systolic PE array, tiled GEMM engine, on-chip memory hierarchy, and ARM/Linux hardware-software interface.**

More importantly, you should be able to explain **why** each architectural component exists, how data moves through the accelerator, and where the performance bottlenecks come from.
