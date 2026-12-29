# Design, Verification, and IHP SG13G2 Physical Implementation of a PicoRV32-Based Edge-AI 1D-CNN SoC

**Project:** `riscv-1dcnn-soc-sg13g2`
**Author:** Hanyang Cyber University — Semiconductor Systems Engineering (portfolio project)
**Revision:** 2026-12-29

---

## Abstract

This report describes a from-scratch SystemVerilog system-on-chip (SoC) built around a PicoRV32 (RV32IMC) CPU core and a custom AXI4-Lite bus fabric. The fabric connects 64 KB of on-chip BRAM, a UART, a 32-bit timer, and a fixed-point one-dimensional convolution (1D-CNN) accelerator for time-series anomaly detection. The accelerator computes four output channels of

$$y[n,c] = \mathrm{ReLU}\!\left(\mathrm{sat}_{16}\!\left(\sum_{k} w[c,k]\,x[n+k] \gg 15\right)\right)$$

with four parallel MAC units in Q1.15 arithmetic. A Python golden model replicates the exact integer semantics, and a cocotb/Verilator regression of 18 tests (five suites, including 120 randomized configurations) matches the hardware bit-exactly. Bare-metal C firmware boots from a BRAM image in full-system Verilator co-simulation and reports a hardware-measured **196.48× speedup** of the accelerator over CPU-only execution (745 vs. 146,380 cycles for the reference *N*=128, *K*=5 workload). The accelerator is additionally wrapped behind a 4-wire SPI slave for pin-count-constrained ASIC integration and verified end-to-end over the serial protocol. Finally, the SPI-wrapped design is implemented to GDSII in the open-source **IHP SG13G2 130 nm BiCMOS** process using the LibreLane RTL-to-GDSII flow.

<!-- ASIC_SUMMARY -->

---

## 1. Introduction and Goals

The project was executed as a complete digital-IC engineering exercise with four goals:

1. **Build a real SoC, not a simulation fragment** — a RISC-V CPU must boot bare-metal firmware from on-chip memory, talk to peripherals over a written-down bus protocol, and produce a user-visible result over UART.
2. **Verification by construction** — a bit-accurate software oracle and a protocol-correct testbench must prove the hardware, and every bug found during verification must become a permanent regression test.
3. **Reproducible open-source flow** — the entire RTL → simulation → firmware → physical-implementation path should run with free tools (Verilator, cocotb, Yosys, LibreLane/OpenROAD/KLayout/Netgen, IHP-Open-PDK).
4. **Tape-out-style physical track** — the accelerator must be packaged for a real process (IHP SG13G2) with timing constraints, area/power metrics, DRC/LVS sign-off, and a GDSII layout.

All measured numbers in this report were produced by the commands listed in Section 8 and are stored under `reports/`.

---

## 2. Architecture

### 2.1 System overview

```mermaid
flowchart LR
    CPU["PicoRV32 (RV32IMC)"] -->|"AXI4-Lite master"| XBAR["axi4lite_xbar\n1M / 4S decoder"]
    XBAR -->|"0x0xxx_xxxx"| BRAM["axi4lite_bram\n64 KB, byte-write"]
    XBAR -->|"0x1xxx_xxxx"| UART["uart\n16-deep TX/RX FIFO"]
    XBAR -->|"0x2xxx_xxxx"| TIMER["timer\n32-bit counter"]
    XBAR -->|"0x3xxx_xxxx"| ACCEL["conv1d_accel\n4× MAC Q1.15 + ReLU"]
    XBAR -.->|"0x4xxx.. unmapped"| ERR["SLVERR responder"]
    ACCEL --> IRQ["irq = irq_en & done"]
    UART --> TXD["uart_txd / uart_rxd"]
    BRAM -.-> FW["firmware.hex\n(64 KB image)"]
```

| Slave | Base address | Size / registers |
| :--- | :--- | :--- |
| BRAM | `0x0000_0000` | 64 KB (`0x0000`–`0xFFFF`), byte-enabled writes, `$readmemh` firmware preload |
| UART | `0x1000_0000` | `CLKDIV` (0x00), `DATA` (0x04), `STATUS` (0x08): `rx_avail`, `tx_busy`, `tx_full`, `rx_full` |
| Timer | `0x2000_0000` | `CTRL` (0x00): bit0 enable, bit1 clear (W1C pulse); `VALUE` (0x04): 32-bit counter |
| 1D-CNN accelerator | `0x3000_0000` | `CTRL`, `STATUS`, `CFG`, `CYCLE_CNT`, `IN_DATA`, `WEIGHT`, `OUT_ADDR`, `OUT_DATA` |
| Unmapped | `0x4000_0000`–`0xFFFF_FFFF` | Crossbar-local `SLVERR` (`2'b10`) on writes; `32'hDEAD_BEEF` on reads |

### 2.2 AXI4-Lite crossbar

`rtl/bus/axi4lite_xbar.sv` implements a single-outstanding, in-order 1-master / 4-slave AXI4-Lite fabric with full VALID/READY handshakes on all five channels:

* **AW/W ordering** — the slave selected by the accepted AW is latched (`wsel_q`, `werr_q`). The W beat is routed using the latched selection if AW was accepted earlier, or using the live decoded address when AW and W handshake in the same cycle. A W beat presented before AW is held off (`m_wready = 0`) until an AW is accepted, so AW and W always reach the same slave.
* **B channel** — the response is taken only from the latched slave, or generated locally as `SLVERR` for unmapped addresses.
* **R channel** — the AR-selected slave is latched (`rsel_q`, `rerr_q`) and the read mux uses the latched selection.

### 2.3 Peripheral details

* **BRAM** (`rtl/peripherals/axi4lite_bram.sv`) — 16,384 × 32-bit array, byte-lane write enables, one-cycle read latency, `$readmemh("firmware.hex")` initialization, correct `commit_now`-based BVALID.
* **UART** (`rtl/peripherals/uart.sv`) — 8N1, programmable integer baud divider (`CLKDIV`), 16-entry TX and RX FIFOs. TX shifts a frame with a start bit, 8 data bits LSB-first and a stop bit; RX uses a 2-FF input synchronizer, a start-edge detector, and samples each bit at its centre (0.5 start, 1.5–8.5 data, 9.5 stop bit periods after the detected edge). Incoming frames are dropped when the RX FIFO is full.
* **Timer** (`rtl/peripherals/timer.sv`) — free-running 32-bit counter enabled at reset; `CTRL.clear` is a write-1 pulse in byte lane 0 that synchronously resets the counter; byte strobes are honoured.
* **AXI4-Lite write shells** — every slave supports both AW-then-W and W-before-AW orderings. A W beat is buffered when it arrives before AW, the write commits only when both AW and W are present, and `BVALID` is asserted only after that commit.

### 2.4 1D-CNN accelerator

`rtl/accel/conv1d_accel.sv` implements the Q1.15 inference core with four parallel `mac_q15` units (one per output channel):

* **Datapath** — 16×16 signed products accumulate into 40-bit signed accumulators. On the store cycle, each result passes through `q15_post`: arithmetic shift right by 15, saturation to signed 16-bit range, then ReLU (`negative → 0`).
* **Buffers** — input buffer `xbuf` (256 × 16-bit, 1W/1R synchronous), weight buffer `wmem` (64 × 16-bit, multi-read flops), output buffer `obuf` (1024 × 16-bit, asynchronous read by `OUT_ADDR`). Input and weight write pointers auto-reset on `start` and on completion.
* **Sequencer** — `IDLE → LOAD → COMPUTE → DONE`. One tap is accumulated per clock per channel and one store cycle is spent per output sample, giving exactly `out_len × (K+1) + 1` busy cycles (`out_len = N − K + 1`).
* **MMIO** — `CTRL` (start pulse, `irq_en`, `soft_reset`), `STATUS` (busy, done W1C), `CFG` (`N`, `K`), hardware `CYCLE_CNT` (start-accept to done), auto-incrementing `IN_DATA`/`WEIGHT`, and flat-indexed `OUT_ADDR`/`OUT_DATA` (`OUT_ADDR = 4n + c`). Invalid configurations (`K = 0`, `K > N`) complete in one cycle with `done = 1`.

### 2.5 SPI ASIC wrapper

`rtl/conv1d_asic_top.sv` wraps the bare accelerator behind a 4-wire mode-0 SPI slave (`spi_cs_n`, `spi_sclk`, `spi_mosi`, `spi_miso`, plus `irq_o`) so that the die needs only 7 signal pins. Frames are 32 bits:

| Bits | Field | Meaning |
| :--- | :--- | :--- |
| `[31]` | `rw` | 1 = read, 0 = write |
| `[30:24]` | `addr[6:0]` | Register word address (offset ≫ 2, 0x00–0x07) |
| `[23:0]` | `data` | Write data / read data |

Writes are applied when the 32nd bit is captured. Reads are pipelined: MISO of frame *N* carries the data for the address issued in frame *N−1*; the internal read is launched as soon as the 8 header bits are in. SCLK must be at most CLK/4; all SPI inputs are 2-FF synchronized into the single `clk` domain.

### 2.6 Firmware

`fw/startup.S` initializes `gp` (`__global_pointer$`) under `.option norelax` before any relaxed global access, sets `sp` to `_stack_top`, zeroes `.bss`, and calls `main()`. `fw/src/main.c` drives the accelerator through a polled MMIO driver, runs the same Q1.15 convolution on the CPU (mode A) and the accelerator (mode B), compares all four output channels against the CPU result and the compiled-in golden vector, and prints the benchmark report over UART.

---

## 3. Verification Methodology

### 3.1 Golden model

`sw_model/golden_conv1d.py` provides two views:

* a **float32 reference** (NumPy) used for the quantization study, and
* a **bit-accurate integer model** that mirrors the RTL exactly: raw 16×16 signed products accumulated in a 40-bit accumulator, floor arithmetic shift by 15 (`>> 15` floor semantics), signed 16-bit saturation, and ReLU.

The quantization study over headroom-scaled signals (input peak 0.9, per-channel L1-normalized kernels) gives a mean relative MSE of **8.54 × 10⁻⁹**, far inside the 1% target (`reports/golden_selftest.log`). The generator produced 120 randomized vectors (N ∈ [8,128], K ∈ [1,8], including saturation and ReLU corners) used by both the firmware and the cocotb regression.

### 3.2 cocotb / Verilator regression

Five cocotb suites (18 tests total) are run by `tools/run_cocotb.py` and wired into `Makefile` and CI:

| Suite | Top | Tests | What is checked |
| :--- | :--- | :---: | :--- |
| `test_conv1d.py` | `conv1d_accel` | 6 | Default config bit-exact vs golden (`CYCLE_CNT=745`); 120 randomized vectors with randomized idle cycles, AXI backpressure, and AW/W ordering (simultaneous, AW-first, W-first); heavy backpressure; STATUS W1C and IRQ; invalid config completion; explicit W-before-AW protocol check |
| `test_uart.py` | `uart` | 4 | TX line decoded bit-by-bit; RX 8N1 frame injection for 0x41/0x00/0xFF/0x55/0xA3; 16-entry RX FIFO fill plus overflow drop; W-before-AW write handshake |
| `test_timer.py` | `timer` | 3 | Counter increments; clear via `CTRL` with `WSTRB=0x1`; enable/disable byte-strobe handling; W-before-AW |
| `test_xbar.py` | `axi4lite_xbar` | 3 | W beat after AW handshake still routes to the AW-selected slave even if AWADDR changes; W-before-AW holds `WREADY`/slave `WVALID` low until AW; unmapped write returns `SLVERR` and clears `BVALID` |
| `test_asic_spi.py` | `conv1d_asic_top` | 2 | Full convolution programmed and read back through the SPI protocol; bit-exact vs golden; `CYCLE_CNT=361` for N=64, K=5; misconfiguration corner |

In addition:

* **Lint** — `make lint` runs Verilator 5 `--lint-only -Wall` on `conv1d_accel`, `soc_top`, and `conv1d_asic_top` with a documented waiver set; 0 warnings.
* **Yosys structural check** — `read_verilog -sv; hierarchy -check; proc; opt; check -assert` on the ASIC top completes with **4,101 cells** (pre-memory-mapping) and no errors.
* **Full-SoC co-simulation** — `make sim-soc` builds a Verilator model of `soc_top` with the compiled firmware image and a C++ testbench that decodes UART TX at 8 cycles/bit. The test fails if no valid benchmark report is printed.

### 3.3 CI

`.github/workflows/ci.yml` has two Ubuntu 24.04 jobs: `rtl-tests` (golden selftest, vector generation, lint, all five cocotb suites) and `fw-and-soc` (RISC-V GCC firmware build, full-SoC simulation, sentinel grep on `reports/soc_uart.log`).

---

## 4. Bugs Found and Fixed During Verification

The verification effort deliberately targeted protocol corners and negative tests. The following real defects were reproduced with failing tests, fixed in RTL/firmware/flow, and locked down with permanent regression checks:

| # | Symptom | Root cause | Fix | Regression |
| :--- | :--- | :--- | :--- | :--- |
| 1 | Full-SoC firmware hangs silently for 80 M+ cycles after reset | `fw/startup.S` never initialized `gp`; linker relaxation rewrote `__bss_end` into `addi t1, gp, -64`, so with `gp=0` the `.bss` zero loop walked the entire address space | Initialize `gp` from `__global_pointer$` under `.option push/norelax/pop` before the first global access | `make sim-soc` prints the benchmark report and PASS |
| 2 | `make sim-soc` fails with Verilator 5.x (`No rule to make target 'tb/tb_soc_top.cpp'`) | Relative `--exe` path combined with `--Mdir`; missing `--build` | Use `$(CURDIR)/tb/tb_soc_top.cpp`, `--Mdir $(CURDIR)/build/soc`, `--build -j 4` | `make sim-soc` |
| 3 | UART RX returns `0x82` when `0x41` is transmitted | RX sampled start bit at the first bit boundary and shifted on the stop bit, producing a one-bit rotation | Sample at bit centres with explicit start/data/stop indices (`rx_bit_q` 0=start, 1–8=data, 9=stop); shift only data bits | `test_uart.py::test_uart_rx_single` |
| 4 | UART RX FIFO can overflow and corrupt pointers | Push logic did not guard on `rx_full` | `rx_push = rx_done && (!rx_full || rx_pop_q)` | `test_uart.py::test_uart_rx_fifo_and_overflow` |
| 5 | Timer clear ignored when written with `WSTRB=0x1` | `t_clr` checked byte lane 1 (`wr_strb_q[1]`) while `CTRL` bit 1 lives in lane 0 | Use `wr_strb_q[0]` | `test_timer.py::test_timer_count_and_clear` |
| 6 | `BVALID` asserted one cycle after a W beat even with no AW handshake | Write shells in `uart.sv`, `timer.sv`, `conv1d_accel.sv` set `bvalid_q` from `w_now` instead of the AW+W commit | Assert `BVALID` only on `commit_now` (both AW and W complete; matches the BRAM slave) | `test_uart.py::test_uart_w_before_aw`, `test_timer.py::test_timer_w_before_aw`, `test_conv1d.py::test_axi_w_before_aw_protocol` |
| 7 | Crossbar routes a W beat to the wrong slave if AWADDR changes after the AW handshake | W routing used live `aw_idx`/`aw_err`; only the B mux used latched `wsel_q` | Latch the AW-selected slave on `aw_go`; route W from the latched selection; hold WREADY low for W-before-AW; enforce single-outstanding | `test_xbar.py` (3 tests) and randomized W-first in `test_conv1d.py` |
| 8 | Yosys 0.33 crashes (`genrtlil.cc:2063`) on `$signed()` in port connections; `done_q` had two drivers | `$signed(w*)`/`$signed(xdata_q)` passed to signed ports of `mac_q15`; `done_q` assigned in both the config/status and sequencer `always` blocks | Declare `w0..w3` and `xdata_q` signed and drop `$signed()`; move `done_q` (including STATUS W1C) into the single sequencer block | `yosys ... check -assert` clean (4,101 cells); `test_conv1d.py::test_status_w1c_and_irq` |
| 9 | SG13G2 flow config pointed at `../../rtl` | Path specified relative to the repository root instead of the `asic_sg13g2/` design directory | Use `dir::../rtl/...` | LibreLane flow reads the sources (Section 6) |

A testbench-timing fragility in `test_invalid_config` (a single STATUS read landing on a busy cycle) was also fixed by polling STATUS until done. It was not an RTL defect.

---

## 5. Measured Results

### 5.1 Verification

| Check | Result | Evidence |
| :--- | :--- | :--- |
| Golden selftest | PASS; mean relative MSE 8.54e-9 | `reports/golden_selftest.log` |
| Verilator lint (3 tops) | 0 warnings | `reports/lint.log` |
| `test_conv1d` (120 vectors) | 6/6 PASS; cycle min 21, max 1000 | `reports/cocotb_conv1d.log` |
| `test_uart` | 4/4 PASS | `reports/cocotb_uart.log` |
| `test_timer` | 3/3 PASS | `reports/cocotb_timer.log` |
| `test_xbar` | 3/3 PASS | `reports/cocotb_xbar.log` |
| `test_asic_spi` | 2/2 PASS; `CYCLE_CNT=361` (N=64, K=5) | `reports/cocotb_spi.log` |
| Yosys structural check | 0 errors, 4,101 cells | Section 3.2 |

### 5.2 Full-system benchmark

Firmware runs the reference workload *N*=128, *K*=5, *C*=4, Q1.15 on the CPU and on the accelerator, compares every output with the CPU result and the linked golden vector, and prints the report over the emulated UART:

| Metric | Value |
| :--- | :--- |
| Software-only convolution (PicoRV32) | **146,380 cycles** (timer-measured) |
| Hardware accelerator (mode B) | **745 cycles** (`CYCLE_CNT`; theory `out_len×(K+1)+1 = 124×6+1`) |
| Speedup | **196.48×** |
| HW == SW == golden | **PASS** |
| Total simulation length | 232,107 cycles (boot, load, both runs, UART I/O) |

### 5.3 ASIC implementation (IHP SG13G2, LibreLane)

<!-- ASIC_SECTION -->

---

## 6. Design Trade-offs and Limitations

1. **Register-based buffers** — `obuf` (16,384 bits), `xbuf` (4,096 bits), and `wmem` (1,024 bits) are implemented as flip-flops rather than SRAM macros because `obuf` has an asynchronous read port and `wmem` is read four times per cycle. This dominates area and power in the physical implementation. The natural next step is to replace these buffers with SG13G2 SRAM macros (e.g., the `RM_IHPSG13` macro family) or to re-pipeline the read paths for single-port synchronous SRAM.
2. **Single-shot accelerator** — the core processes one inference at a time; there is no DMA or streaming interface. `IN_DATA`/`WEIGHT` are written word-by-word through MMIO.
3. **Limited configuration space** — `N` is 8-bit (default 128, ≤ 255 within the 256-word input buffer), `K` is 4-bit; "invalid" configurations complete immediately with `done`.
4. **Verification scope** — the design has randomized bit-accurate functional regression, protocol tests, and lint, but no SVA assertions, coverage collection, formal verification, or gate-level simulation with the final netlist; the SPI wrapper's read pipeline is verified functionally but has no UVM-style scoreboard.
5. **FPGA track** — the Artix-7 wrapper, constraints, and build notes are provided, but no Vivado bitstream or utilization/timing report has been generated because Vivado is not available in the development environment.
6. **CPU core** — PicoRV32 is vendored from YosysHQ (ISC license) and not designed as part of this project; the project's contribution is the bus fabric, peripherals, accelerator, firmware, verification, and physical flow.

---

## 7. Future Work

* Replace flip-flop buffers with SG13G2 SRAM macros and re-run place-and-route to quantify area/power reduction.
* Add SVA protocol checkers for the AXI4-Lite shells and crossbar, plus functional coverage metrics.
* Run gate-level simulation of the LibreLane final netlist against the cocotb testbench.
* Synthesize and implement the Arty A7-35T FPGA target and record utilization/Fmax.
* Extend the firmware with an interrupt-driven driver and a streaming inference demo.

---

## 8. Reproducibility

Tool versions used for the measurements in this report: Verilator 5.020 (lint/tests), cocotb 1.9.2 with Python 3.12, NumPy, `riscv64-unknown-elf-gcc` 13.2, Yosys 0.33, LibreLane (see Section 5.3) with the IHP-Open-PDK SG13G2.

```bash
# Golden model + vectors
make vectors

# Lint + verification
make lint
make test          # conv1d_accel, 120 vectors
make test-periph   # UART, Timer, crossbar
make test-spi      # SPI-wrapped ASIC top

# Firmware and full-SoC simulation
make fw
make sim-soc

# ASIC physical implementation (LibreLane + IHP SG13G2 PDK)
# See asic_sg13g2/README.md
```

Repository layout:

```text
rtl/           soc_top, crossbar, BRAM/UART/Timer, conv1d_accel, mac_q15,
               conv1d_asic_top, core/picorv32.v
sw_model/      golden_conv1d.py and 120 generated vectors
tb/            five cocotb suites + full-SoC C++ harness
fw/            bare-metal firmware (startup.S, link.ld, main.c, driver)
tools/         run_cocotb.py, makehex.py
fpga/          Arty A7-35T wrapper, constraints, notes
asic_sg13g2/   LibreLane config, SDC, PPA collector, results/
docs/          TECHNICAL_REPORT.md, report.tex, images/
reports/       verification logs and ASIC results
```

## 9. License

The project code is released under the MIT License (see `LICENSE`). `rtl/core/picorv32.v` is vendored unmodified from [YosysHQ/picorv32](https://github.com/YosysHQ/picorv32) under the ISC license (`rtl/core/LICENSE.picorv32`). The IHP SG13G2 PDK files used by the flow are covered by the IHP-Open-PDK license and are not redistributed in this repository.
