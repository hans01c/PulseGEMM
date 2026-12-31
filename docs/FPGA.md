# FPGA Build Guide — Simulation vs. Real Hardware, and Reading Quartus's Reports

This project has **two independent toolchains that verify different things**, and it's easy
to conflate them:

| | Tool | Verifies | Needs a board? |
|---|---|---|---|
| **RTL simulation** | Questa*-Intel FPGA Starter Edition | The SystemVerilog logic is functionally correct | No |
| **Quartus hardware build** | Quartus Prime + Platform Designer | The design fits, meets timing, and can be programmed onto a real Cyclone V | Yes, eventually |

Passing 373/373 simulation checks (see [README.md](../README.md)) proves the *arithmetic and
FSM logic* is correct. It says nothing about whether the design fits on the chip, meets timing,
or is wired correctly into the HPS. That's what this document covers.

---

## Part 1 — Running the simulation

This is the fast, iterate-in-seconds loop used for Phases 1–7's RTL. No board, no Platform
Designer, no `.sof` — just compile the SystemVerilog and run the testbench.

### Toolchain

Questa*-Intel FPGA Starter Edition ships bundled with Quartus Prime Lite (installed at
`C:\altera_lite\25.1std\questa_fse\win64\` on this machine). It's free, but `vsim` (the
simulator) needs a no-cost license file from the Intel FPGA Self Service Licensing Center,
set via the `LM_LICENSE_FILE` environment variable. `vlib`/`vlog` (library setup and
compilation) work without a license — only actually *running* a simulation needs one.

### The three-step flow

```powershell
$VLIB = "C:\altera_lite\25.1std\questa_fse\win64\vlib.exe"
$VLOG = "C:\altera_lite\25.1std\questa_fse\win64\vlog.exe"
$VSIM = "C:\altera_lite\25.1std\questa_fse\win64\vsim.exe"

& $VLIB work                                              # 1. create a work library
& $VLOG -sv <rtl files...> <testbench file>               # 2. compile
& $VSIM -c -do "run -all; quit" work.<testbench_module>   # 3. run headless, auto-exit
```

- `vlib work` — creates the compiled-design library Questa writes into. Do this once per
  simulation directory (deleting/recreating `work/` is the usual "start clean" move).
- `vlog -sv ...` — compiles every RTL file the testbench depends on, plus the testbench
  itself, into `work`. `-sv` turns on SystemVerilog (IEEE 1800) parsing — required for
  `always_ff`, `logic`, `typedef enum`, unpacked array ports, and `generate`/`genvar`, all of
  which this project's RTL uses. **File order doesn't matter** to `vlog` — it elaborates the
  whole design graph after compiling everything.
- `vsim -c -do "run -all; quit" work.<module>` — `-c` means headless (no waveform GUI, just
  console output), `-do "run -all; quit"` runs the simulation to completion (`$finish` in the
  testbench) and exits automatically instead of dropping into an interactive `vsim>` prompt.

See the [testbench-dependency table in README.md](../README.md#building-and-simulating) for
the exact file list per phase.

### Reading testbench output

Every testbench here follows the same self-checking pattern: each assertion prints
`PASS`/`FAIL`, a running `errors`/`checks` counter accumulates, and the run ends with either
`ALL N CHECKS PASSED` or `X/N CHECKS FAILED`, followed by `$finish`. Grep the vsim log for
`FAILED` or the final summary line — you never need to read a waveform to know if a run passed.

### The `run/<timestamp>-<name>/` convention

Every simulation session's full output — `vlib`/`vlog`/`vsim` logs, one file per testbench,
plus a `summary.txt` — is kept under `run/<timestamp>-<name>/` (e.g.
`run/20260906-174442-phase7_gemm_accelerator/`), never overwritten or deleted. This makes every
run individually reproducible and diffable against an earlier one — useful when a fix changes
pass/fail counts and you want to see exactly what changed.

### If Questa's license setup is a hassle

**Icarus Verilog** (`iverilog -g2012 ...` / `vvp`) is a lighter, fully free alternative — the
RTL and testbenches here don't use anything Questa-specific. Only the Questa path has actually
been exercised in this project, though.

---

## Part 2 — The real hardware build: Platform Designer → Quartus → `.sof`

This is the much slower, much more failure-prone path that turns verified RTL into something
that actually runs on the DE1-SoC's ARM+FPGA silicon. Unlike Part 1, this needs the Quartus
GUI, Platform Designer, and (for this specific board) a WSL1 install. What follows is a
record of what this project's build actually required, including the gotchas — not a generic
Quartus tutorial.

### 2.1 Start from Terasic's GHRD, not a blank project

The DE1-SoC's HPS (ARM Cortex-A9 + DDR3 SDRAM controller + peripherals) has enough
board-specific configuration — DDR3 pin timing, boot source, peripheral muxing — that
hand-configuring it from scratch risks a board that doesn't boot at all. Terasic ships a
**Golden Hardware Reference Design (GHRD)** matched to each board hardware revision (this
board is Rev.H2 → the Rev.H System CD) with all of that already correct. This project's
Quartus project lives at `quartus_project/de1_soc_GHRD/`, starting from that GHRD and adding
one new IP block (`gemm_accelerator`) rather than building HPS configuration from zero.

### 2.2 Wrapping `gemm_accelerator.sv` as a Platform Designer component

Platform Designer (formerly Qsys) needs a component definition — an `_hw.tcl` file describing
the module's ports, parameters, and interfaces (clock/reset/Avalon-MM) — before it can be
dropped into a system and wired up. The normal path is the **Component Editor** GUI wizard:
point it at the RTL, and its "Signals & Interfaces" step lets you drag each port onto the
interface it belongs to (e.g. drag `rst_n` out of the auto-detected Avalon slave grouping and
onto the reset interface).

**In this environment, that drag-and-drop step did not work** — `rst_n` stayed stuck inside
the `avalon_slave_0` grouping (misread with role `beginbursttransfer`), which produced burst
and "interface must have an associated reset" errors that couldn't be fixed through the GUI.

The fix: **hand-write the `_hw.tcl` file directly**, bypassing the wizard's Signals &
Interfaces step entirely. See
`quartus_project/de1_soc_GHRD/ip/gemm_accelerator/gemm_accelerator_hw.tcl` — it's plain Tcl
using Platform Designer's own component API (`add_interface`, `add_interface_port`,
`set_interface_property`, ...), fully readable and editable by hand. The one property that
matters most functionally: `set_interface_property avalon_slave_0 readLatency 1` — this is
the literal Platform Designer parameter for the uniform 1-cycle read latency
`gemm_accelerator.sv` was deliberately designed around (see
[hps_integration_guide.md §2.1](hps_integration_guide.md#21-what-was-actually-built-tiled-n4)).
Dropping this file into the project's `ip/` folder and refreshing Platform Designer's IP
Catalog picked it up correctly, with clock/reset/`avalon_slave_0` all in the right places —
no further GUI wrestling needed.

**Lesson generalized:** if a Platform Designer Component Editor GUI step (especially
drag-and-drop signal reassignment) misbehaves, hand-authoring the `_hw.tcl` is a fully
supported, robust fallback — not a hack. It's the same file the wizard would have generated.

### 2.3 Wiring the component into the GHRD system

Once the component appeared in the IP Catalog, adding it to `soc_system.qsys` and connecting
it needed three interfaces:

- **Clock** — connected to `clk_0.clk`, matching every other peripheral already in the GHRD
  (`button_pio`, `jtag_uart`, `intr_capturer_0`, ...), not `hps_0.h2f_reset`/HPS clock output
  directly. Following the existing pattern in a GHRD you didn't design yourself is safer than
  a plausible-sounding alternative.
- **Reset** — same idea, `clk_0.clk_reset`.
- **`avalon_slave_0`** — connected to the Lightweight HPS-to-FPGA bridge master, landing at
  base address `0x0000`–`0x03ff` inside that bridge's address window (confirmed in the System
  Contents / Address Map view — Quartus assigns this automatically based on the register
  count `4 + 3*N*N` declared in the `_hw.tcl`'s parameters, it isn't something you pick).

After connecting all three, the system shows **0 Errors** in Platform Designer's message pane.
This is the point to visually re-check the Address Map before generating anything — small
accidental clicks while browsing it (a stray connection between unrelated modules) are easy to
introduce and easy to miss; `Ctrl+Z` recovers cleanly if you catch one.

### 2.4 Generate HDL — and the WSL1 requirement

Clicking **Generate → Generate HDL...** on `soc_system.qsys` is what actually turns the
`.qsys` system description into synthesizable Verilog for every IP block, including
re-deriving the HPS SDRAM (DDR3 EMIF) controller's calibration/sequencer logic to match this
exact system's HPS configuration.

**That specific step — HPS SDRAM sequencer regeneration — requires a Nios II Command Shell
build flow that, on Windows, only works under WSL1, not WSL2.** This has been true since
Quartus 19.1/19.2 (when Nios II EDS moved off Cygwin onto WSL) and was still true testing
against Quartus Prime Lite 25.1 in this project. Getting this wrong doesn't produce an
obviously-WSL-related error at first — it surfaces as `generate_hps_sdram.tcl` failing with
`child process exited abnormally`.

**Setting this up, in the order that actually worked here:**

1. **Enable the underlying Windows optional components** (not just installing a WSL
   distro — the "Windows Subsystem for Linux" legacy component and the VM platform both need
   to be on):
   ```powershell
   dism.exe /online /enable-feature /featurename:Microsoft-Windows-Subsystem-Linux /all /norestart
   dism.exe /online /enable-feature /featurename:VirtualMachinePlatform /all /norestart
   ```
   Reboot after this. (`wsl --status` reporting *"您目前的電腦設定不支援 WSL1"* / "your current
   configuration doesn't support WSL1" is the sign this step was skipped.)

2. **Install Ubuntu and force it to WSL1** (installing via `wsl --install` defaults to WSL2,
   which is the wrong version for this specific build flow):
   ```powershell
   wsl --install -d Ubuntu
   # after reboot / first-run username+password setup:
   wsl --set-default-version 1
   wsl --set-version Ubuntu 1
   wsl --list --verbose        # confirm VERSION column shows 1, not 2
   ```

3. **Install the build tools the Nios II Makefile needs** (a fresh Ubuntu install has
   neither):
   ```bash
   sudo apt update
   sudo apt install -y build-essential dos2unix
   ```

4. **Work around an Intel-side `.exe`-extension bug.** Even with everything above correct,
   `Generate HDL` can still fail with `Command 'wsl' not found` — reported *from inside* the
   Ubuntu shell itself (recognizable by the Debian-style `sudo apt install wsl` suggestion).
   This is a known issue in Intel's own Nios II Command Shell scripts: WSL's Windows-interop
   PATH only resolves exact filenames, so a script call to plain `wsl` doesn't find
   `wsl.exe` even though it's sitting right there on the interop `PATH`. Fix with a symlink
   inside Ubuntu:
   ```bash
   sudo ln -s /mnt/c/Windows/System32/wsl.exe /usr/local/bin/wsl
   which wsl && wsl --version   # should now resolve and print a version
   ```

With all four steps done, `Generate HDL` completes ("complete with warnings" — the warnings
are the usual benign ones, e.g. `'Quick' simulation modes are NOT timing accurate`, not new
problems from this fix).

### 2.5 Compiling: don't just hit "Start Compilation"

`Generate HDL`'s output includes an easy-to-miss instruction:

> Remember to run the `hps_sdram_p0_pin_assignments.tcl` script after running Synthesis and
> before Fitting.

This matters because the HPS SDRAM's pin I/O standards, drive strength, and termination
(`SSTL-15`, `CURRENT_STRENGTH_NEW`, `INPUT_TERMINATION`, ...) are calibration-derived and get
written into the `.qsf` by this script — they aren't in the RTL or the `.qsys` file, and
skipping this step leaves the design with incomplete/default pin assignments for the SDRAM
interface. The actual sequence used:

1. `Processing → Start → Start Analysis & Synthesis` (not full compile)
2. `Tools → Tcl Scripts...` → run
   `quartus_project/de1_soc_GHRD/soc_system/synthesis/submodules/hps_sdram_p0_pin_assignments.tcl`
3. *Then* `Processing → Start Compilation` for the rest (Fitter → Assembler)

**One more false alarm to know about:** running that Tcl script in step 2 can print a
confusing Tcl traceback (`while executing "exec $cmd -t [info script] $project_name"`)
*after* the log already shows `Quartus Prime Timing Analyzer was successful. 0 errors, 1
warning` and `Evaluation of Tcl script ... was successful`. This is Tcl's `exec` command
treating *any* stderr output from the subprocess as an error condition — even completely
harmless output like `TBBmalloc: skip allocation functions replacement in ucrtbase.dll: ...`
(an Intel runtime library diagnostic, not a real problem). If the log already reports success
above the traceback, the traceback itself is noise — confirm by grepping the resulting
`.qsf` for the expected assignments (`SSTL-15`, `CURRENT_STRENGTH_NEW`, ...) and checking its
timestamp instead of trusting the traceback at face value.

---

## Part 3 — What each Quartus compilation report means

A full `Start Compilation` run produces several report files under
`quartus_project/de1_soc_GHRD/output_files/`. Each corresponds to one *stage* of the compile
flow, in this order:

```text
Analysis & Synthesis  →  Fitter  →  Assembler  →  (Timing Analyzer runs throughout)
   soc_system.map.*        soc_system.fit.*        soc_system.asm.rpt      soc_system.sta.*
```

### `soc_system.flow.rpt` — the top-level summary

The one file that summarizes the whole run: which stages ran, how long each took, and the
final pass/fail + warning count for each. Start here when something fails — it tells you
*which* stage to dig into.

### `soc_system.map.summary` — Analysis & Synthesis

This stage translates the RTL (SystemVerilog + the generated Platform Designer HDL) into a
generic technology-mapped netlist — Cyclone V logic primitives, not yet placed or routed onto
specific physical locations on the die. This project's actual numbers at this stage:

```text
Total registers          : 5136
Total pins                : 382
Total block memory bits   : 526,848
Total DSP Blocks          : 16
Total PLLs / DLLs         : 0 / 1
```

`Logic utilization (in ALMs)` reads `N/A` here — ALM (**Adaptive Logic Module**, Cyclone V's
basic logic cell) counts only become meaningful after placement, which is the Fitter's job,
not Synthesis's.

### `soc_system.fit.summary` — the Fitter (placement & routing)

This is the stage that actually assigns every logic element and memory block to a physical
location on the chip and routes the connections between them. This is the report that answers
"does it fit, and how full is the chip":

```text
Fitter Status               : Successful
Device                      : 5CSEMA5F31C6
Logic utilization (in ALMs) : 3,739 / 32,070 ( 12 % )
Total registers             : 5,279
Total pins                  : 382 / 457 ( 84 % )
Total block memory bits     : 526,848 / 4,065,280 ( 13 % )
Total RAM Blocks            : 69 / 397 ( 17 % )
Total DSP Blocks            : 16 / 87 ( 18 % )
Total PLLs                  : 0 / 6 ( 0 % )
Total DLLs                  : 1 / 4 ( 25 % )
```

What each line means:
- **ALMs** — the general-purpose logic budget (LUTs + registers, bundled as Cyclone V's
  adaptive logic module). 12% used, plenty of headroom — most of this design's footprint is
  the HPS peripheral glue from the GHRD itself, not the accelerator.
- **Registers** — total flip-flops used across the whole design (HPS glue + `gemm_accelerator`
  + everything else in the GHRD).
- **Pins** — physical I/O pins used vs. available on the package. 84% is high because this
  figure includes every HPS-to-board pin the GHRD already wires (DDR3, Ethernet, USB, HDMI,
  ...), not anything this project added.
- **Block memory bits / RAM Blocks** — on-chip M10K BRAM usage. This *is* where
  `gemm_accelerator`'s footprint shows up: the activation/weight/output buffers from Phase 5
  (`phase5/rtl/activation_buffer.sv` etc.) map onto these.
- **DSP Blocks: 16 / 87** — the hardware multiply-accumulate units. **This number is a direct,
  checkable sanity test of the design**: the default `N=4` systolic array has exactly 16 PEs
  (`4×4`), each with one `mac.sv` instance doing one multiply per cycle — and Quartus mapped
  exactly 16 DSP blocks. If this number were higher or lower than the PE count, that would be
  a red flag that synthesis inferred something unexpected (e.g. failing to use hardened DSP
  multipliers and falling back to ALM-based multiplication instead, which would also show up
  as a much larger ALM count).
- **PLLs / DLLs** — clock-management hardware. The `1/4` DLL comes from the HPS SDRAM
  controller's DQS delay-locked loop, not from this project's own logic (`gemm_accelerator`
  runs on the existing `clk_0` clock domain, no new PLL needed).

### `soc_system.sta.summary` — Timing Analyzer

This is the stage that checks whether the *routed* design (from the Fitter) can actually run
correctly at its target clock speed(s), across process/voltage/temperature corners. It reports
several check *types* per clock domain, each with a **Slack** and a **TNS**:

- **Setup** — is data stable *early enough* before the next clock edge samples it? (The check
  that limits how fast you can clock the design.)
- **Hold** — is data stable *long enough after* the clock edge, so the receiving register
  doesn't accidentally sample the *next* cycle's value too early?
- **Recovery / Removal** — the asynchronous-reset equivalents of setup/hold: how soon before/
  after a clock edge a reset signal is allowed to change.
- **Minimum Pulse Width** — is the clock signal itself held high/low long enough each half-cycle?

**Slack** is how much timing margin is left (positive = met, with that much room to spare;
negative = a violation — the design might not run reliably at that speed). **TNS** (Total
Negative Slack) sums up all *violations* on that check across the whole design — `0.000`
means no violations of that type anywhere. Every check in this project's `.sta.summary` shows
positive slack and `TNS: 0.000` — the design meets timing on every clock, in every corner.

The corners themselves — `Slow 1100mV 85C`, `Fast 1100mV 0C`, etc. — are worst-case process/
voltage/temperature combinations Quartus checks against, not different operating modes you
choose; "Slow" models the chip running slower than typical (worst case for setup), "Fast"
models it running faster than typical (worst case for hold). Seeing both checked with margin
to spare is what "meets timing across the guaranteed operating range" actually means.

The two clock domains worth recognizing by name in this report:
- `clock_50_1` — the board's 50 MHz input oscillator, feeding most of the GHRD's fabric logic
  (including `gemm_accelerator`, on the `clk_0` domain it's wired to).
- `...hps_sdram_pll:pll|afi_clk_write_clk` — the HPS SDRAM controller's internally-generated
  DDR3 write clock, running much faster and checked separately since it's a different clock
  domain entirely.

A separate **DDR report** (referenced at the bottom of `.sta.summary`) covers DDR3-specific
timing (write/read leveling margins etc.) in more depth than the general STA summary — worth
opening specifically if HPS SDRAM reliability is ever in question on real hardware, not
something this project needed to dig into since the Fitter/STA already reported success.

### `soc_system.asm.rpt` — the Assembler

This is the stage that takes the fitted, timing-clean design and serializes it into an actual
bitstream — the `.sof` file that gets shifted into the FPGA's configuration memory. Two things
in this report are worth reading past the pass/fail line:

- **`JTAG usercode` / `Checksum`** — a fingerprint of this specific compiled design
  (`0x029747B1` in this build). Useful for confirming "is the board currently running the
  build I think it is" via the Programmer's readback, without re-flashing to check.
- **Warning (11713):** *"The configuration of the Hard Processor Subsystem (HPS) within this
  design has changed. The Preloader software that initializes the HPS requires an update."*
  This is not cosmetic — it's the Assembler telling you that because `gemm_accelerator` was
  added to the HPS's FPGA-fabric side, **the HPS Preloader (the first-stage bootloader that
  runs before Linux) needs to be regenerated** from
  `hps_isw_handoff/soc_system_hps_0/` via the Preloader Support Package Generator, or the
  board may fail to boot Linux at all — this is the next real step before SD-card bring-up,
  not something to skip.

The `Warning (18236)` about `NUM_PARALLEL_PROCESSORS` not being set, seen in every stage's log,
is purely a performance-tuning suggestion (parallelize the compile across more CPU cores) —
safe to ignore.

### The other output files, briefly

- **`.sof`** — the actual bitstream, for JTAG programming via the Quartus Programmer (what
  `Tools → Programmer` loads).
- **`.rbf`** ("raw binary file") — the same bitstream converted to the format used for
  SD-card-based FPGA configuration at boot (as opposed to JTAG), relevant once this moves to
  booting standalone from an SD card instead of being programmed over USB-Blaster each time.
- **`.pin`** — the final pin assignment table in plain text, one line per physical pin.
- **`.done`** — an empty marker file Quartus uses internally to track that compilation
  finished; not meant to be read.

---

## Part 4 — Where this project actually stands

`soc_system.sof` compiles cleanly (0 Fitter/Assembler errors, timing met on every checked
corner) with `gemm_accelerator` wired into the GHRD at Lightweight HPS-to-FPGA offset
`0x0000`–`0x03ff`. **The board has since been programmed, the register interface verified live
on real silicon, and the full `phase7/sw/gemm_test.c` cross-compiled and run** — an actual
8×8×8 GEMM, computed entirely on the FPGA fabric and retrieved by Linux running on the ARM
core, matching the software reference element-by-element (`PASS`). See Part 5. Phase 7's
completion criterion is met.

See [hps_integration_guide.md §8](hps_integration_guide.md#8-recommended-build-order) for
how this fits into the overall build order.

---

## Part 5 — Getting Linux up and proving the register interface works on real hardware

This is the account of what actually happened turning a programmed `.sof` into a live,
Linux-controlled `gemm_accelerator` — the part that comes after "compile succeeds," where
most of the remaining friction turned out to live. None of these problems were in the RTL;
all of them were in the surrounding board/OS/toolchain plumbing.

### 5.1 SD card: the plain console image, not a desktop one

Terasic's Linux BSP directory
(`https://download.terasic.com/downloads/cd-rom/de1-soc/linux_BSP/`) has several prebuilt SD
card images. `DE1_SoC_SD.zip` (~65 MB, console-only, no framebuffer/desktop) is the right
choice here — small, boots fast, and everything this project needs (a shell, `/dev/mem`,
`wget`) is a command-line concern, not a GUI one. Flash the extracted `.img` with
**Win32DiskImager** or balenaEtcher (pick the SD card's actual drive letter carefully — this
overwrites the entire card).

**Tempting but not worth it:** switching to one of the Ubuntu-based images
(`DE1_SoC_UBUNTU.zip`, `de1soc_ubuntu_1604.zip`) to get a real package manager (`apt`, so
`gcc`/`python3` are one command away) sounds appealing once you hit the "no compiler on the
board" wall in §5.5. In practice these images are Ubuntu 14.04/16.04 vintage, long past EOL —
their baked-in `apt` sources almost certainly point at mirrors that no longer serve those
releases, so `apt install` would likely just fail a different way. Cross-compiling on the
host (§5.5) sidesteps this entirely and was more reliable in practice.

### 5.2 MSEL must be `00000`, and it's not the board's default

The DE1-SoC's `SW10` (silkscreened `MSEL`) selects the FPGA's configuration source. The
board ships in **Active Serial** mode (self-configures from onboard EPCS flash at power-up).
Booting Linux from an SD card needs a completely different mode — **`MSEL[4:0] = 00000`**,
where the HPS's own Preloader/U-Boot loads and configures the FPGA itself as an early boot
step, instead of the FPGA self-configuring before the HPS even starts. All five switches on
`SW10` need to be pushed to the side of the switch body silkscreened `0`. Get this wrong and
the symptom is total silence on the UART console — not a partial boot, nothing at all — which
looks identical to a UART wiring/driver problem, which is exactly the wrong rabbit hole to go
down first (see §5.3's postmortem below).

### 5.3 The UART chip: don't assume FTDI

DE1-SoC boards commonly ship with an onboard USB-UART bridge for the HPS console, reached
through a dedicated Mini-USB port (a *different* port from the JTAG/USB-Blaster one — easy to
plug into the wrong one). Which chip is actually on the board varies by revision/production
batch, and guessing wrong wastes real time chasing driver installs that will never bind:

- Check **Device Manager → the unrecognized device → Properties → Details → Hardware Ids**.
  The first component of the ID (`USB\VID_xxxx`) is the actual vendor: `VID_0403` is FTDI,
  `VID_10C4` is Silicon Labs. This board turned out to be `VID_10C4&PID_EA70` — a **Silicon
  Labs CP2105** dual-UART bridge, not FTDI. Install the matching driver
  (`https://www.silabs.com/developer-tools/usb-to-uart-bridge-vcp-drivers`) rather than
  guessing.
- The CP2105 exposes **two** COM ports (Windows names them "Standard" and "Enhanced" — that
  exact pairing of names is itself a signature of this specific chip). Only one is wired to
  the HPS console; the other goes nowhere useful on this board. There's no way to tell which
  from the driver alone — **try both** (115200-8-N-1) and power-cycle the board while
  connected; the live one shows U-Boot SPL output immediately.
- If a terminal client silently fails to even open a window (no error, just a stray Windows
  system sound), don't assume the port is bad — try a different client first. PuTTY
  mysteriously refused to open a window in this environment; **Tera Term**
  (`https://osdn.net/projects/ttssh2/releases/`) connected on the first try on the exact same
  COM port and settings.

### 5.4 Programming the FPGA: the GUI Programmer can silently fail where the CLI doesn't

Quartus Programmer's GUI reported a bare **"(Failed)"** with no visible error text anywhere in
the window, even after digging through every menu — reproducibly, across multiple attempts,
after `Auto Detect` prompted to disambiguate the device (several Cyclone V part numbers share
a JTAG ID) and a generic `5CSEMA5` got left in the chain instead of being replaced by the
exact part the `.sof` was built for (`5CSEMA5F31`). Deleting the device and re-adding the
`.sof` via `Add File...` (letting Quartus infer the exact matching part from the file itself,
rather than picking one from `Auto Detect`'s list) fixed the mismatch — but the GUI *still*
failed silently afterward for no discernible reason.

**The command-line tool worked immediately, with the same file, same cable:**

```powershell
& "C:\altera_lite\25.1std\quartus\bin64\quartus_pgm.exe" -c "DE-SoC" -m JTAG -o "p;quartus_project/de1_soc_GHRD/output_files/soc_system.sof@2"
```

`-c "DE-SoC"` is the cable name (matches what `Hardware Setup...` shows in the GUI), `@2` is
the device's position in the JTAG chain (the HPS itself is device 1; the FPGA fabric is
device 2 on a Cyclone V SoC). This produced a clean `Configuration succeeded -- 1 device(s)
configured` every time it was tried, including after later re-programming the same board
following a reboot. **Lesson: when a Quartus GUI tool fails with no visible diagnostic, try
the equivalent command-line tool before spending more time in the GUI** — it prints everything
to the console directly, with nothing to go dig for.

**FPGA configuration is volatile SRAM, lost on more resets than you'd expect.** Any full HPS
reboot (even a plain `reboot` from the Linux shell) can drop the FPGA fabric's configuration
along with it — re-run the `quartus_pgm` command after any reboot, before assuming the
hardware is in the state you last left it.

### 5.5 `/dev/mem` from Linux: three separate problems stacked on top of each other

Getting a single register read to work from the HPS's own Linux userspace took longer than
everything before it combined, because three unrelated problems were stacked on top of each
other and each one had to be diagnosed and cleared before the next one became visible:

**Problem 1 — `STRICT_DEVMEM` blocks `/dev/mem` outright.** The very first attempt
(`dd if=/dev/mem ...`) failed with `Bad address` on *any* physical address, including the
HPS's own always-present Reset Manager register — not something a disabled bridge could
explain. This kernel's `/dev/mem` driver refuses arbitrary physical-address access by default;
the fix is the kernel boot parameter **`iomem=relaxed`**.

**Problem 2 — the boot script silently discards a manually-set `bootargs`.** Setting
`setenv bootargs '... iomem=relaxed'; saveenv` in U-Boot appeared to work, but
`/proc/cmdline` after boot showed a completely different string, with no trace of the edit.
`printenv` revealed why: `bootcmd` runs `mmcboot`, and `mmcboot` itself does
`setenv bootargs console=ttyS0,115200 root=${mmcroot} rw rootwait;bootz ...` — it *rebuilds*
`bootargs` from scratch every boot, unconditionally overwriting whatever was set by hand. The
fix is editing `mmcboot` itself, not `bootargs`:
```
setenv mmcboot 'setenv bootargs console=ttyS0,115200 root=${mmcroot} rw rootwait iomem=relaxed;bootz ${loadaddr} - ${fdtaddr}'
saveenv
```
**Lesson: before editing a U-Boot env var, check what actually consumes it** (`printenv`,
full dump) — a variable that looks like the obvious knob can be silently rebuilt by whatever
`bootcmd` actually calls.

**Problem 3 — even with `iomem=relaxed`, plain `dd`/`cat` still can't reach MMIO.** After
fixing Problems 1 and 2, `/proc/cmdline` correctly showed `iomem=relaxed` — and `dd` against
the target register *still* returned `Bad address`. The remaining issue: on ARM Linux,
`/dev/mem` accessed through ordinary `read()`/`write()` syscalls (which is all `dd`, `cat`,
`od` ever do) generally only works for real RAM. Peripheral/MMIO physical addresses — like the
Lightweight HPS-to-FPGA bridge window this project's registers live in — need `mmap()`
instead, which goes through a different kernel code path (`xlate_dev_mem_ptr`). This is
exactly why standalone tools like `devmem`/`devmem2` exist and use `mmap()` internally rather
than plain file I/O — and this board's minimal console image had neither `devmem` as a
standalone binary nor as a BusyBox applet (`busybox devmem` → `applet not found`).

The fix: a ~40-line C program (`phase7/sw/devmem_mini.c`) doing exactly what `devmem2` does —
`open("/dev/mem")`, `mmap()` a page at the target physical address, read/write through a
`volatile unsigned int *` into it. With no compiler on the board itself (`which gcc`/`python3`
→ nothing), this had to be **cross-compiled** on the host and transferred over:

```bash
# inside the WSL1 Ubuntu instance already set up for the Nios II/WSL flow (§2.4):
sudo apt install -y gcc-arm-linux-gnueabihf
arm-linux-gnueabihf-gcc -static -O2 -o devmem_mini devmem_mini.c
```
`-static` matters here: it sidesteps any glibc/uClibc version mismatch between the
cross-compiler's toolchain and whatever ancient libc this 2013-era rootfs ships, since a
statically-linked binary only needs the kernel's syscall ABI to match (which is stable) — not
any particular userspace library version.

**Getting the binary onto the board** turned into its own small detour: the natural move —
mount the SD card's ext3 rootfs partition on Windows via **Ext2Fsd** and copy the file
directly — hit a wall where Ext2Fsd's own volume manager correctly saw the partition, but
Windows Explorer's native layer didn't honor it and kept prompting to *format* the drive
(a real risk — that dialog must be cancelled, never confirmed). Rather than fight a flaky
third-party filesystem driver, the simpler path was to drop the binary onto the SD card's
**FAT32 boot partition** instead (`D:` in Windows — natively readable/writable, no extra
tools needed, this is the same partition already holding `zImage`/`socfpga.dtb`), then mount
that partition *from inside Linux* once booted and copy from there:
```bash
mkdir -p /mnt/boot
mount -t vfat /dev/mmcblk0p1 /mnt/boot
cp /mnt/boot/devmem_mini /home/root/devmem_mini   # NOT /root/ -- see below
chmod +x /home/root/devmem_mini
```
One more small surprise here: this image's root user's home directory is **`/home/root`**,
not `/root` (`/root` doesn't exist at all — confirmed via `ls -la /`, and `$HOME`/`pwd` after
login both say `/home/root`). A minimal embedded rootfs is not obligated to follow the
FHS convention every desktop distro takes for granted.

### 5.6 First payoff: the register interface responds correctly

With all three `/dev/mem` problems cleared and the binary in place:
```bash
/home/root/devmem_mini 0xFF200004      # read STATUS
# 0xff200004 = 0x00000000               -- reset state: done=0, load_req=0, tile_done=0

/home/root/devmem_mini 0xFF200000 0x1  # write CONTROL.start = 1
/home/root/devmem_mini 0xFF200004      # read STATUS again
# 0xff200004 = 0x00000002               -- load_req bit now set
```
`STATUS` flipping from `0x0` to `0x2` (bit 1, `load_req`) immediately after writing `start`
is exactly the `IDLE → LOAD` transition `gemm_controller.sv`'s FSM was designed and simulated
to perform — now observed over real silicon, driven by Linux running on the ARM core, through
the actual HPS-to-FPGA bridge, not a testbench.

### 5.7 The real payoff: `gemm_test.c` passes on hardware

`phase7/sw/gemm_test.c` — the full 8×8×8 host program from
[hps_integration_guide.md §2.1](hps_integration_guide.md#21-what-was-actually-built-tiled-n4),
not a hand-poked single register — cross-compiles and transfers exactly the same way
`devmem_mini` did (§5.5):
```bash
# WSL1 Ubuntu:
arm-linux-gnueabihf-gcc -static -O2 -o gemm_test gemm_test.c
# board, after copying it over via the FAT32 partition trick:
chmod +x /home/root/gemm_test
/home/root/gemm_test
```
One gotcha that resurfaced here: after a reboot between the §5.6 register test and this run,
`gemm_test` hung indefinitely in its `STATUS`-polling loop — a direct consequence of §5.4's
"FPGA configuration is volatile" lesson: the fabric's configuration had been lost across the
reboot, so nothing was actually listening on the bridge behind the polling loop's reads.
Re-running the `quartus_pgm` command from §5.4 (no GUI, no reboot needed) and re-running
`gemm_test` immediately after fixed it. **The output on the next run:**
```text
      63      29    -116     206     149      35     -63     126
     125     528    -700     -22    -188      -9     391     467
     895     136     141     392     738    -395     440      85
     716     353    -320     -29     406    -593      99     207
    -458     300       7    -445    -193    -102    -281     194
     -47     170    -415    -467     605    -706    -682    -287
     -79     196    -260      92     356    -129     912    -180
    -206     458     199    -589    -681     391    -608     472
PASS
```
An 8×8×8 INT8 GEMM (`M_TILES=N_TILES=K_TILES=2` over the physical 4×4 array — 8 separate
tile-passes, accumulated and drained through exactly the tiling logic Phase 6 designed and
Phase 7 wrapped), computed on real Cyclone V fabric, retrieved by Linux running on the ARM
core over the actual HPS-to-FPGA bridge, matching a plain triple-loop software reference
element-by-element. This is the concrete, checkable proof that every layer between `mac.sv`
(Phase 1) and a Linux userspace program (Phase 7) actually works end to end on hardware, not
just in simulation — the same numbers `phase7/tb/gemm_accelerator_tb.sv` already proved in
Questa, now reproduced on silicon.
