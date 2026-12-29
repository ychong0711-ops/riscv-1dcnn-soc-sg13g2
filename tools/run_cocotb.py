#!/usr/bin/env python3
# -----------------------------------------------------------------------------
# run_cocotb.py -- cocotb runner wrapper (Verilator)
# Project : riscv-1dcnn-soc-sg13g2
#
# Usage:
#   python3 tools/run_cocotb.py                        # conv1d regression
#   python3 tools/run_cocotb.py --module test_asic_spi \
#            --top conv1d_asic_top                     # SPI wrapper test
#   python3 tools/run_cocotb.py --trace                # + FST waveform dump
# -----------------------------------------------------------------------------
import argparse
import os
import sys

from cocotb.runner import get_runner

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# cocotb's runner exports the runner process' sys.path as PYTHONPATH for the
# simulation, so adding the tb/ and repo directories here makes the test
# modules (and sw_model) importable inside the simulation.
sys.path.insert(0, os.path.join(REPO, "tb"))
sys.path.insert(0, REPO)


def sources_for(top):
    accel = [
        os.path.join(REPO, "rtl", "accel", "mac_q15.sv"),
        os.path.join(REPO, "rtl", "accel", "conv1d_accel.sv"),
    ]
    if top == "conv1d_asic_top":
        return accel + [os.path.join(REPO, "rtl", "conv1d_asic_top.sv")]
    if top == "uart":
        return [os.path.join(REPO, "rtl", "peripherals", "uart.sv")]
    if top == "timer":
        return [os.path.join(REPO, "rtl", "peripherals", "timer.sv")]
    if top == "axi4lite_xbar":
        return [os.path.join(REPO, "rtl", "bus", "axi4lite_xbar.sv")]
    return accel


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--top", default="conv1d_accel")
    ap.add_argument("--module", default="test_conv1d")
    ap.add_argument("--trace", action="store_true",
                    help="dump FST waveform into sim_build/")
    ap.add_argument("--results", default="results.xml")
    args = ap.parse_args()

    build_args = ["--timing"]
    if os.environ.get("COCOTB_PUBLIC"):
        build_args += ["--public-flat-rw"]
    if args.trace:
        build_args += ["--trace-fst"]

    runner = get_runner("verilator")
    runner.build(
        verilog_sources=sources_for(args.top),
        hdl_toplevel=args.top,
        build_dir=os.path.join(REPO, "sim_build"),
        always=True,
        build_args=build_args,
    )
    runner.test(
        hdl_toplevel=args.top,
        test_module=args.module,
        build_dir=os.path.join(REPO, "sim_build"),
        results_xml=args.results,
        test_args=(["--trace"] if args.trace else []),
        extra_env={"CONV_REGRESS_ITERS": os.environ.get("CONV_REGRESS_ITERS",
                                                        "100")},
    )


if __name__ == "__main__":
    main()
