# -----------------------------------------------------------------------------
# Makefile -- riscv-1dcnn-soc-sg13g2 top-level build/test targets
# Project : riscv-1dcnn-soc-sg13g2
#
#   make vectors   : generate golden test vectors (.hex/.h) + error report
#   make lint      : Verilator lint of all RTL
#   make test      : cocotb regression (conv1d_accel, bit-accurate, 120 vecs)
#   make test-periph : cocotb tests for UART, Timer and AXI4-Lite crossbar
#   make test-spi  : cocotb regression of the SPI ASIC wrapper
#   make fw        : build bare-metal firmware -> fw/build/firmware.hex
#   make sim-soc   : Verilator full-SoC co-simulation, UART log -> reports/
#   make wave      : cocotb run with FST waveform dump (GTKWave-viewable)
#   make asic      : print IHP SG13G2 (LibreLane) flow instructions
#
# Prereqs (Debian/Ubuntu): verilator >= 5, python3 + cocotb, numpy,
# gcc-riscv64-unknown-elf (only for make fw / make sim-soc)
# -----------------------------------------------------------------------------
PYTHON  ?= python3
VERILATOR ?= verilator

RTL_ACCEL = rtl/accel/mac_q15.sv rtl/accel/conv1d_accel.sv
RTL_ALL   = $(RTL_ACCEL) rtl/bus/axi4lite_xbar.sv \
            rtl/peripherals/axi4lite_bram.sv rtl/peripherals/uart.sv \
            rtl/peripherals/timer.sv
RTL_SOC   = $(RTL_ALL) rtl/soc_top.sv rtl/core/picorv32.v
RTL_ASIC  = $(RTL_ACCEL) rtl/conv1d_asic_top.sv

LINT_WAIVERS = -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
               -Wno-PINMISSING -Wno-PINCONNECTEMPTY \
               -Wno-BLKSEQ -Wno-GENUNNAMED -Wno-SYNCASYNCNET

.PHONY: all vectors lint test test-uart test-timer test-xbar test-periph \
        test-spi wave fw sim-soc asic clean

all: vectors lint test fw

vectors:
	$(PYTHON) sw_model/golden_conv1d.py --selftest | tee reports/golden_selftest.log
	$(PYTHON) sw_model/golden_conv1d.py --gen-vectors

lint:
	$(VERILATOR) --lint-only -Wall $(LINT_WAIVERS) $(RTL_ALL) \
	    --top-module conv1d_accel
	$(VERILATOR) --lint-only -Wall $(LINT_WAIVERS) $(RTL_SOC) \
	    --top-module soc_top
	$(VERILATOR) --lint-only -Wall $(LINT_WAIVERS) $(RTL_ASIC) \
	    --top-module conv1d_asic_top
	@echo "lint OK (all 3 top modules)"

test:
	mkdir -p reports
	CONV_REGRESS_ITERS=120 $(PYTHON) tools/run_cocotb.py \
	    --results results_conv1d.xml | tee reports/cocotb_conv1d.log

test-uart:
	mkdir -p reports
	$(PYTHON) tools/run_cocotb.py --top uart --module test_uart \
	    --results results_uart.xml | tee reports/cocotb_uart.log

test-timer:
	mkdir -p reports
	$(PYTHON) tools/run_cocotb.py --top timer --module test_timer \
	    --results results_timer.xml | tee reports/cocotb_timer.log

test-xbar:
	mkdir -p reports
	$(PYTHON) tools/run_cocotb.py --top axi4lite_xbar --module test_xbar \
	    --results results_xbar.xml | tee reports/cocotb_xbar.log

test-periph: test-uart test-timer test-xbar

test-spi:
	mkdir -p reports
	$(PYTHON) tools/run_cocotb.py --top conv1d_asic_top \
	    --module test_asic_spi --results results_spi.xml \
	    | tee reports/cocotb_spi.log

wave:
	$(PYTHON) tools/run_cocotb.py --trace --results results_wave.xml
	@echo "waveform: sim_build/dump.fst (open with GTKWave)"

fw:
	$(MAKE) -C fw all

sim-soc: fw
	mkdir -p build/soc_run reports
	$(VERILATOR) --cc $(RTL_SOC) --top-module soc_top \
	    --exe $(CURDIR)/tb/tb_soc_top.cpp -o vsoc --Mdir $(CURDIR)/build/soc \
	    --build -j 4 \
	    -GUART_CLK_DIV=8 -O2 -CFLAGS "-O2 -DUART_BIT_CYCLES=8" \
	    -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-PINMISSING \
	    --x-assign 0 --x-initial 0
	cp fw/build/firmware.hex build/soc_run/
	cp build/soc/vsoc build/soc_run/
	cd build/soc_run && ./vsoc | tee ../../reports/soc_uart.log

asic:
	@echo "IHP SG13G2 RTL-to-GDSII flow (LibreLane): see asic_sg13g2/README.md"
	@echo "  1. Install LibreLane + IHP-Open-PDK (SG13G2)"
	@echo "  2. cd asic_sg13g2 && librelane config.json   (or: openlane config.json)"
	@echo "  3. Reports -> asic_sg13g2/results/ ; GDSII view in KLayout"

clean:
	rm -rf sim_build build results*.xml
	$(MAKE) -C fw clean
