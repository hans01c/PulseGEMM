# Tiny INT8 Edge AI Accelerator — Final Architecture

Target platform: **Terasic DE1-SoC (Intel Cyclone V SoC)** — ARM Cortex-A9 (HPS) + FPGA fabric.

This document describes the **target end-state design**: a parameterized INT8 systolic GEMM
engine, tiled to handle matrices larger than the physical PE array, controlled by embedded
Linux running on the HPS, with bias + ReLU fused on the output path so the accelerator can
execute a full quantized linear layer, fed directly from DDR via DMA instead of per-element
register writes.

> **This is the destination, not a snapshot of what's built today.** It combines everything
> through Phase 9 of the [learning roadmap](project_learning_roadmap.md) — including DMA and
> the bias/ReLU unit, neither of which exist yet. For what's actually implemented and verified
> right now (a register-fed, per-tile-loaded 4×4 array, no DMA, no bias/ReLU), see the
> [main README's status table](../README.md#status) and the **real** register map in
> [hps_integration_guide.md §2.1](hps_integration_guide.md#21-what-was-actually-built-tiled-n4).
> [FPGA.md](FPGA.md) covers how the currently-implemented design was actually built and
> compiled onto hardware. Section 4 below is the *target* register map (DMA-oriented); don't
> confuse it with the one that's really wired up today.

## At a glance

| | |
|---|---|
| **Compute core** | 4×4 INT8 systolic array, output-stationary, `generate`-parameterized (any `N`) |
| **Datapath** | INT8×INT8 multiply, INT32 accumulate |
| **Handles matrices larger than 4×4?** | Yes — tiled: the controller loops the physical array over `M/4 × N/4 × K/4` sub-tiles |
| **Output path** | Bias-add → ReLU → requantize INT32 → INT8 (target only — not built yet, Phase 8) |
| **Data movement** | DMA between DDR and on-chip BRAM buffers (target only — not built yet) |
| **Host interface** | Avalon-MM control/status registers over the HPS-to-FPGA bridge |
| **Software** | Embedded Linux on the ARM Cortex-A9 (HPS), `/dev/mem` → UIO → kernel driver, staged |
| **Reference workload** | MNIST-style 2-layer MLP: `784 → 128 (ReLU) → 10` |

## Contents

1. [System Architecture](#1-system-architecture)
2. [Operational Flow](#2-operational-flow)
3. [Sequence Diagrams](#3-sequence-diagrams)
4. [Register Map (target)](#4-register-map-target)
5. [Data Type & Quantization](#5-data-type--quantization)
6. [Mapping to the MNIST Workload](#6-mapping-to-the-mnist-workload)

---

## 1. System Architecture

```mermaid
graph LR
    classDef arm fill:#dbeafe,stroke:#1d4ed8,color:#1e3a8a
    classDef bridge fill:#ede9fe,stroke:#6d28d9,color:#4c1d95
    classDef fpga fill:#fef3c7,stroke:#b45309,color:#78350f
    classDef compute fill:#fed7aa,stroke:#c2410c,color:#7c2d12

    subgraph HPS["HPS -- ARM Cortex-A9 / Embedded Linux"]
        direction TB
        APP["C Application<br/>(load weights, tile scheduling,<br/>quantization params)"]:::arm
        DRV["MMIO Driver<br/>(/dev/mem or UIO)"]:::arm
        APP --> DRV
    end

    BRIDGE["HPS-to-FPGA Bridge<br/>(Avalon-MM)"]:::bridge
    DRV --> BRIDGE

    subgraph FPGA["FPGA Fabric"]
        direction TB
        REGS["Control / Status Registers<br/>0x00 CONTROL (start)<br/>0x04 STATUS (done)<br/>0x08 M  0x0C N  0x10 K<br/>0x14 ACT_ADDR  0x18 W_ADDR  0x1C OUT_ADDR"]:::fpga
        BRIDGE --> REGS

        CTRL["GEMM Controller / FSM<br/>(tile sequencer)"]:::fpga
        REGS --> CTRL

        DMA["DDR Access<br/>(Avalon-MM master / DMA)"]:::fpga
        CTRL --> DMA

        subgraph BUF["On-Chip Buffers (BRAM)"]
            direction TB
            ABUF["Activation Buffer"]:::fpga
            WBUF["Weight Buffer"]:::fpga
        end
        DMA --> ABUF
        DMA --> WBUF
        CTRL --> ABUF
        CTRL --> WBUF

        subgraph PEARR["4x4 INT8 Systolic Array"]
            direction TB
            ROW0["PE PE PE PE"]:::compute
            ROW1["PE PE PE PE"]:::compute
            ROW2["PE PE PE PE"]:::compute
            ROW3["PE PE PE PE"]:::compute
            ROW0 --> ROW1 --> ROW2 --> ROW3
        end
        ABUF --> PEARR
        WBUF --> PEARR
        CTRL --> PEARR

        ACC["INT32 Accumulator<br/>(partial-sum across tiles)"]:::compute
        PEARR --> ACC

        BIASRELU["Bias Add + ReLU<br/>(requantize to INT8)"]:::compute
        ACC --> BIASRELU

        OBUF["Output Buffer"]:::fpga
        BIASRELU --> OBUF
        OBUF --> DMA

        CTRL --> REGS
    end

    OBUF -. "results in DDR" .-> APP
    REGS -. "done flag" .-> DRV
```

<sub>🔵 HPS software &nbsp;·&nbsp; 🟣 HPS-FPGA bridge (the ARM/FPGA boundary) &nbsp;·&nbsp; 🟡 FPGA control/glue &nbsp;·&nbsp; 🟠 FPGA compute datapath</sub>

**Reading the diagram:** solid arrows are data/control that moves every tile pass, flowing
generally left to right — HPS software on the left, across the bridge, through FPGA
control/glue, into the orange compute datapath (systolic array → accumulator → bias/ReLU) on
the right. The two dotted arrows looping back to the left (`results in DDR`, `done flag`)
aren't hardware signals — they represent *what the ARM application ends up observing* once the
dust settles: a finished tensor sitting in DDR, and a status bit it polls (or gets interrupted
on).

### Component summary

| Block | Role |
|---|---|
| **HPS application** | Loads the quantized model (INT8 weights, biases, scale factors), computes tiling schedule, writes MMIO registers, polls/interrupts for completion, reads results back from DDR. |
| **HPS-FPGA bridge** | Avalon-MM bridge exposing FPGA registers and memory to the ARM address space (memory-mapped I/O). |
| **Control/status registers** | `CONTROL.start`, `STATUS.done`, matrix dims `M/N/K`, and DDR base addresses for activations, weights, and output. |
| **GEMM controller (FSM)** | Sequences tile loads, drives the systolic array through each 4×4 tile, accumulates partial sums across the `K` dimension, and asserts `done`. |
| **Activation / weight buffers** | On-chip BRAM holding the current tile so the PE array is never stalled waiting on DDR. |
| **4×4 systolic PE array** | The compute core: INT8×INT8→INT32 MACs, output-stationary, data forwarded PE-to-PE each cycle. |
| **Accumulator** | Holds INT32 partial sums across successive `K`-tiles until a full output tile is complete. |
| **Bias/ReLU unit** | Adds bias, applies ReLU, requantizes INT32 → INT8 for the next layer or final output. |
| **Output buffer → DDR** | Buffers finished output tile before it's DMA'd/written back to DDR for the ARM side to read. |

---

## 2. Operational Flow

End-to-end flow for one GEMM / linear-layer invocation, including the tiling loop needed when
the logical matrix is larger than the physical 4×4 array.

```mermaid
flowchart LR
    classDef arm fill:#dbeafe,stroke:#1d4ed8,color:#1e3a8a
    classDef fpga fill:#fef3c7,stroke:#b45309,color:#78350f
    classDef decision fill:#fee2e2,stroke:#b91c1c,color:#7f1d1d
    classDef terminal fill:#dcfce7,stroke:#15803d,color:#14532d

    A(["Start: ARM app has X, W, b in DDR"]):::terminal --> B["Compute tiling schedule<br/>M/4, N/4, K/4 tiles"]:::arm
    B --> C["Write M, N, K and DDR base addrs<br/>to control registers"]:::arm
    C --> D["Set CONTROL.start = 1"]:::arm
    D --> E{"FSM: IDLE -> LOAD"}:::decision

    E --> F

    subgraph OUTER["FPGA loop -- once per output tile (M/4 x N/4)"]
        subgraph INNER["inner loop -- once per K-tile (K/4)"]
            F["Fetch activation + weight tile<br/>into BRAM"]:::fpga
            G["Stream tile into systolic array<br/>MAC across 4x4 PEs"]:::fpga
            H["Accumulate into INT32 psum"]:::fpga
            F --> G --> H
        end
        I{"More K-tiles left<br/>for this output tile?"}:::decision
        H --> I
        I -- "yes, next K-tile" --> F
        J["Apply Bias + ReLU<br/>requantize to INT8"]:::fpga
        I -- "no, tile accumulated" --> J
        K["Write output tile to<br/>output buffer / DDR"]:::fpga
        J --> K
    end

    L{"More output tiles left<br/>(M x N)?"}:::decision
    K --> L
    L -- "yes, next tile" --> F
    M["FSM: DONE"]:::fpga
    L -- "no, all tiles done" --> M

    M --> N["STATUS.done = 1"]:::fpga
    N --> O{"ARM: poll STATUS<br/>or wait for IRQ"}:::decision
    O -- "not done yet" --> O
    O -- "done" --> P["Read output tensor from DDR"]:::arm
    P --> Q(["End: result available to<br/>next layer / classification"]):::terminal
```

<sub>🔵 runs on the ARM/HPS side &nbsp;·&nbsp; 🟡 runs on the FPGA side &nbsp;·&nbsp; 🔴 decision point &nbsp;·&nbsp; 🟢 start/end</sub>

The two boxed regions make the nesting explicit: the outer box is "once per output tile," the
inner box inside it is "once per `K`-tile" — the same nesting as the triple-loop tiling model
(`M/N` outer, `K` inner) rather than something you have to reconstruct from where the arrows
loop back to.

**Key points**

- Tiling turns one logical `M×N×K` GEMM into a triple loop over 4×4 sub-tiles; the controller re-uses the same physical PE array for every tile.
- Partial sums accumulate **across `K`-tiles** before bias/ReLU is applied — bias/ReLU must only run once per finished output tile, not per `K`-tile.
- For the MNIST-style network (`784→128 ReLU→10`), the second linear layer reuses the same hardware with different `M/N/K` and no separate output activation beyond argmax on the ARM side.

**How this maps to what's actually implemented today (Phase 6/7):** the *shape* of this flow
— outer loop over output tiles, inner loop accumulating across `K`-tiles, drain once per
finished tile — is exactly what `phase6/rtl/gemm_controller.sv` does right now, verified in
simulation. What's different in the target version above: tile *data* comes from DMA fetching
DDR directly into the buffers (box `F`), instead of the host writing each tile's `A`/`B`
values into registers one at a time the way `phase7/rtl/gemm_accelerator.sv` works today; and
box `J` (bias + ReLU) doesn't exist yet at all.

---

## 3. Sequence Diagrams

### 3.1 Control handshake — ARM ↔ FPGA (transaction-level)

```mermaid
sequenceDiagram
    participant App as ARM App (Linux)
    participant Drv as MMIO Driver
    participant Reg as Control/Status Regs
    participant FSM as GEMM Controller
    participant Buf as Act/Weight Buffers
    participant PE as Systolic Array
    participant Out as Output Buffer / DDR

    App->>Drv: write(M, N, K, ACT_ADDR, W_ADDR, OUT_ADDR)
    Drv->>Reg: MMIO store (config regs)
    App->>Drv: write(CONTROL.start = 1)
    Drv->>Reg: MMIO store (CONTROL)
    Reg->>FSM: start pulse

    loop for each output tile (M/4 x N/4)
        loop for each K-tile (K/4)
            FSM->>Buf: fetch activation + weight tile (DDR->BRAM)
            Buf->>PE: stream A, B into array (4 cycles fill)
            PE->>PE: MAC + forward each cycle
            PE->>FSM: partial sum ready
        end
        FSM->>PE: bias + ReLU + requantize
        PE->>Out: write output tile
    end

    FSM->>Reg: STATUS.done = 1
    App->>Drv: poll read(STATUS)
    Drv->>Reg: MMIO load (STATUS)
    Reg-->>App: done = 1
    App->>Out: read result tensor from DDR
```

### 3.2 Cycle-accurate timing — 4×4 systolic array (one tile pass)

Skewed input feeding is required so each PE sees the correct `A`/`B` operands on the same cycle (see roadmap Phase 3 "why simultaneous feeding fails"). Rows/cols are skewed by one cycle per index.

```text
Cycle:        0    1    2    3    4    5    6    7    8    9
A row0 in:   a00  a01  a02  a03   -    -    -    -    -    -
A row1 in:    -   a10  a11  a12  a13   -    -    -    -    -
A row2 in:    -    -   a20  a21  a22  a23   -    -    -    -
A row3 in:    -    -    -   a30  a31  a32  a33   -    -    -

B col0 in:   b00  b10  b20  b30   -    -    -    -    -    -
B col1 in:    -   b01  b11  b21  b31   -    -    -    -    -
B col2 in:    -    -   b02  b12  b22  b32   -    -    -    -
B col3 in:    -    -    -   b03  b13  b23  b33   -    -    -

PE[0][0] MAC: -    x    x    x    x    -    -    -    -    -   -> C00 valid @ cycle 4
PE[3][3] MAC: -    -    -    -    -    -    x    x    x    x   -> C33 valid @ cycle 9 (last)

Drain/read:   -    -    -    -    -    -    -    -    -    x   -> full output tile latched
```

- **Fill latency**: `2N - 1` cycles for an `N×N` array (here `N=4` → 7 cycles) before the last operand pair reaches its PE.
- **Total latency per tile**: fill + drain ≈ `2N` cycles, dominated by pipeline depth, not by `N²` MAC count — this is the throughput advantage of the systolic dataflow.
- **Output-stationary**: `psum` stays resident in each PE across the whole tile; only `A`/`B` move, which is why the accumulator only needs to capture results once per completed tile rather than every cycle.

---

## 4. Register Map (target)

This is the **target, DMA-oriented** register map — matrix dimensions and DDR base addresses
only, since the accelerator fetches tile data itself via DMA instead of receiving it through
registers. It is **not** what's wired up today.

| Offset | Name | Description |
|---|---|---|
| `0x00` | `CONTROL` | bit 0 = `start` (write 1 to launch) |
| `0x04` | `STATUS` | bit 0 = `done` (poll or IRQ) |
| `0x08` | `M` | output rows |
| `0x0C` | `N` | output cols |
| `0x10` | `K` | reduction dimension |
| `0x14` | `ACT_ADDR` | DDR base address of activation tensor |
| `0x18` | `W_ADDR` | DDR base address of weight tensor |
| `0x1C` | `OUT_ADDR` | DDR base address for output tensor |

> **What's actually implemented right now** is a different, register-fed map — no DMA, no
> `ACT_ADDR`/`W_ADDR`/`OUT_ADDR`, the host writes each tile's `A`/`B` values directly into
> `A_DATA`/`B_DATA` registers and reads `OUT_DATA` back the same way, one tile at a time. See
> [hps_integration_guide.md §2.1](hps_integration_guide.md#21-what-was-actually-built-tiled-n4)
> for that map and the handshake sequence that goes with it — that's the one
> `phase7/sw/gemm_test.c` actually talks to.

---

## 5. Data Type & Quantization

- Operands: INT8 (signed), weights and activations.
- MAC accumulation: INT32, to avoid overflow across `K` up to at least a few hundred.
- Requantization: after bias-add and ReLU, INT32 → INT8 using a per-layer scale factor computed offline (not in the datapath) and applied by the bias/ReLU unit before the next layer consumes the tensor.

The MAC/accumulate side of this (INT8 → INT32) is built and verified today. The
bias/ReLU/requantize side is **Phase 8, not started yet** — right now a finished GEMM's raw
INT32 partial sums are what comes back through `OUT_DATA`, with no bias, activation, or
requantization applied.

---

## 6. Mapping to the MNIST Workload

**Phase 8 target, not built yet** — included here to show *why* the accelerator has a
bias/ReLU unit and DMA at all, not just a bare GEMM engine.

```text
784 input
   ↓  (tiled GEMM: M=1,N=128,K=784)
Linear 784 -> 128   [FPGA: GEMM + bias]
   ↓
ReLU                [FPGA: fused in bias/ReLU unit]
   ↓  (tiled GEMM: M=1,N=10,K=128)
Linear 128 -> 10     [FPGA: GEMM + bias]
   ↓
Argmax               [ARM: trivial, done in software]
```

Both linear layers reuse the identical 4×4 systolic hardware; only the `M/N/K` register values and DDR addresses change between the two `CONTROL.start` invocations.

---

**See also:** [learning roadmap](project_learning_roadmap.md) for how each phase builds
toward this design, [hps_integration_guide.md](hps_integration_guide.md) for the practical,
currently-implemented Phase 7 build (the real register map, Avalon-MM wrapper, Linux
integration path), and [FPGA.md](FPGA.md) for how that implementation was actually compiled
and wired onto the DE1-SoC.
