#!/usr/bin/env python3
# -----------------------------------------------------------------------------
# makehex.py -- raw firmware binary -> full-image Verilog $readmemh hex
# Project : riscv-1dcnn-soc-sg13g2
#
# Produces one 32-bit little-endian word per line, padding to the full BRAM
# size so simulation and FPGA bitstream init are fully deterministic.
#
# Usage: python3 tools/makehex.py firmware.bin firmware.hex [size_kb]
# -----------------------------------------------------------------------------
import argparse
import struct
import sys


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("binfile")
    ap.add_argument("hexfile")
    ap.add_argument("size_kb", nargs="?", type=int, default=64)
    args = ap.parse_args()

    data = open(args.binfile, "rb").read()
    total = args.size_kb * 1024
    if len(data) > total:
        sys.exit(f"firmware binary {len(data)} B exceeds {total} B BRAM")
    data += b"\x00" * (total - len(data))
    assert len(data) % 4 == 0

    with open(args.hexfile, "w") as f:
        for i in range(0, len(data), 4):
            (word,) = struct.unpack_from("<I", data, i)
            f.write(f"{word:08x}\n")
    print(f"{args.hexfile}: {total//4} words ({len(data)//4} used)")


if __name__ == "__main__":
    main()
