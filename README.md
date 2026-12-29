# riscv-1dcnn-soc-sg13g2

**AXI4-Lite RISC-V Edge-AI (1D-CNN) SoC — FPGA prototyping & IHP SG13G2
130nm ASIC implementation track**

A from-scratch SystemVerilog SoC: a PicoRV32 (RV32IMC) CPU talking over a
custom AXI4-Lite crossbar to a **Q1.15 fixed-point 1D-CNN hardware
accelerator** (4 parallel MACs + ReLU), 64 KB on-chip BRAM, UART and Timer
peripherals — verified bit-exactly against a Python golden model, run
end-to-end in Verilator co-simulation with bare-metal C firmware, and
prepared for the IHP SG13G2 open-source 130 nm BiCMOS PDK (LibreLane
RTL-to-GDSII flow).

## Verified results (all measured in this repo's simulation runs)

| Item | Result |
| :--- | :--- |
| cocotb regression, conv1d_accel | **6/6 tests PASS**, 120 randomized vectors (N∈[8,128], K∈[1,8], full-range saturation/ReLU corners) — **bit-exact 100% match** vs Python golden model, under randomized AXI backpressure and AW/W ordering (including W-before-AW) |
| Quantization study (float32 vs Q1.15) | mean relative MSE **8.5e-9** (< 1% target) |
| Full-SoC boot (Verilator, no FPGA) | PicoRV32 boots from BRAM image, UART banner + benchmark report printed over the serial TX pin |
| SW-only conv (CPU, 128×5×4, Q1.15) | **146,380 cycles** (Timer-measured; gcc 13.2 build) |
| HW accelerator, same task | **745 cycles** (hardware `CYCLE_CNT`; matches theory `out_len×(K+1)+1 = 124×6+1`) |
| **Speedup** | **196.48×** |
| HW vs SW vs Python-golden comparison | **PASS** (bit-exact, inside the firmware) |
| UART slave test (cocotb) | **4/4 PASS**: TX bit-level decode; RX 8N1 frame injection, 16-entry RX FIFO + overflow drop; W-before-AW handshake |
| Timer / crossbar tests (cocotb) | **3/3 + 3/3 PASS**: timer clear/enable byte strobes, W-before-AW; xbar AW-address latch, W-before-AW hold, unmapped SLVERR |
| SPI ASIC wrapper (cocotb) | full convolution programmed & read back over 4-wire SPI — bit-exact vs golden; `CYCLE_CNT=361` = theory for N=64,K=5 |

Reproduce locally:

```bash
make vectors      # golden model selftest + .hex/.h vector generation
make lint         # Verilator lint (3 top modules)
make test         # conv1d_accel cocotb regression (120 vectors)
make test-periph  # UART (TX/RX/W-before-AW), Timer, AXI4-Lite crossbar tests
make test-spi     # SPI ASIC wrapper regression
make fw           # riscv64-unknown-elf-gcc bare-metal firmware -> firmware.hex
make sim-soc      # full-SoC Verilator run, UART log -> reports/soc_uart.log
make wave         # GTKWave-viewable FST trace of the accelerator
```

`reports/` contains the logs of the runs that produced the table above.

## Architecture

```text
+--------------------------------------------------------------+
|                         soc_top.sv                           |
|  +-----------+     +------------------------------------+    |
|  | PicoRV32  |<--->| axi4lite_xbar (1M / 4S decoder)    |    |
|  | (RV32IMC) |AXI4L+---+----------+----------+--------+---+    |
|  +-----------+     |          |          |        |        |
|        ^           v          v          v        v        |
|        |      +---------+ +--------+ +--------+ +---------+ |
|        +------| BRAM    | | UART   | | Timer  | | conv1d_ | |
|               | 64KB    | | TX/RX  | | 32-bit | | accel   | |
|               +---------+ +--------+ +--------+ +---------+ |
+------------------------------------------------+-------------+
                                                 |
                              +------------------v---------------+
                              | conv1d_asic_top.sv (SPI wrapper) |
                              |  -> IHP SG13G2 130nm GDSII flow  |
                              +----------------------------------+
```

* **Memory map** — BRAM `0x0000_0000` (64 KB), UART `0x1000_0000`,
  Timer `0x2000_0000`, 1D-CNN accel `0x3000_0000`.
* **Accelerator** — Q1.15 (`int16`), input N (default 128), kernel K (default
  5), 4 output channels, 4-MAC parallel pipeline with ReLU; MMIO per the
  design doc (CTRL / STATUS / CFG / CYCLE_CNT / IN_DATA / WEIGHT / OUT_ADDR /
  OUT_DATA); weights written tap-major (`w[c][k]` for k, then c).
* **AXI4-Lite** — every slave and the crossbar implement full
  VALID/READY handshakes including W-before-AW ordering (BVALID only after
  both AW and W; the crossbar latches the AW-selected slave and holds
  WREADY low until AW is accepted); regression tests inject randomized
  master-side backpressure and AW/W orderings.
* **Interrupt** — `irq = irq_en & done` exported from the accelerator (level,
  W1C status).

## Repository layout

```text
sw_model/       golden_conv1d.py (float32 + bit-accurate Q1.15) + vectors/
rtl/            soc_top, axi4lite_xbar, bram/uart/timer, conv1d_accel, mac_q15,
                conv1d_asic_top (SPI ASIC wrapper), core/picorv32.v (vendored)
tb/             test_conv1d.py, test_uart.py, test_timer.py, test_xbar.py,
                test_asic_spi.py (cocotb), tb_soc_top.cpp (full-SoC co-sim)
fw/             bare-metal firmware: startup.S, link.ld, main.c (SW vs HW
                benchmark), conv1d_driver.c
tools/          run_cocotb.py (cocotb runner), makehex.py (BRAM image)
fpga/           Arty A7-35T XDC + wrapper + build notes
asic_sg13g2/    LibreLane config.json, SDC, PPA collector, analog scaffold
docs/           report.tex (IEEE-style), images/ (FST trace)
.github/        CI: lint + all regressions + firmware build + SoC sim
reports/        logs of the verification runs referenced above
```

## FPGA (Arty A7-35T)

See [fpga/README.md](fpga/README.md): Vivado project setup, pin mapping
(100 MHz, USB-UART 115200), and how to capture LUT/FF/BRAM/DSP utilization
and Fmax for the results table.

## ASIC (IHP SG13G2)

See [asic_sg13g2/README.md](asic_sg13g2/README.md): LibreLane flow for the
SPI-wrapped accelerator, 40/80 MHz reference targets, STA/PPA deliverables,
DRC/LVS sign-off checklist, and the optional Phase-4 analog (LDO/OTA)
extension scaffold.

## License notes

* `rtl/core/picorv32.v` is vendored unmodified from
  [YosysHQ/picorv32](https://github.com/YosysHQ/picorv32) — ISC license
  (`rtl/core/LICENSE.picorv32`).
* Everything else in this repository is original work.
