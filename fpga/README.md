# FPGA Prototyping (Digilent Arty A7-35T)

Phase 2 deliverable: run the full SoC (PicoRV32 + AXI4-Lite fabric + BRAM +
UART + Timer + conv1d_accel) on real hardware and collect the SW-vs-HW
benchmark from the serial console.

## Prerequisites

* Vivado 2022.x or newer (any edition, WebPACK covers Artix-7 35T)
* Firmware image: `make fw` at the repo root produces `fw/build/firmware.hex`
  (full 64 KB BRAM image, `$readmemh` format)

## Build steps

1. Create a RTL project for `xc7a35ticsg324-1L` (Arty A7-35T).
2. Add sources:
   * `fpga/soc_fpga_top.sv` (set as top)
   * `rtl/soc_top.sv`, `rtl/bus/axi4lite_xbar.sv`,
     `rtl/peripherals/{axi4lite_bram,uart,timer}.sv`,
     `rtl/accel/{mac_q15,conv1d_accel}.sv`, `rtl/core/picorv32.v`
   * `fpga/arty_a7_35t.xdc` as constraints
3. Add `fw/build/firmware.hex` as a design source file (so `$readmemh`
   resolves it during synthesis; Vivado initializes the BRAM in the
   bitstream).
4. `Generate Bitstream` and program the board.
5. Open a serial terminal (115200-8N1) and watch the benchmark report:

```text
=== riscv-1dcnn-soc-sg13g2 :: Edge-AI 1D-CNN SoC ===
N=128 K=5 C=4  Q1.15
[SW] cycles   = ...
[HW] cycles   = 745
[HW] speedup  = ...
[CHECK] HW==SW==golden : PASS
### DONE ###
```

## Resource / timing reporting

After implementation, export:

```tcl
report_utilization -file fpga/reports/utilization.rpt
report_timing_summary -file fpga/reports/timing.rpt
```

Record LUT / FF / BRAM / DSP48 usage and Fmax in the README results table
(the DSP48 count comes from the 4 Q1.15 MACs plus the PicoRV32 fast-mul).

## Notes

* `picorv32.v` is vendored from <https://github.com/YosysHQ/picorv32>
  (ISC license, see `rtl/core/LICENSE.picorv32`).
* The accelerator interrupt is wired to an LED and exported on `soc_top`;
  the benchmark firmware polls `STATUS.done` (polling does not skew the
  measurement because `CYCLE_CNT` is measured in hardware).
