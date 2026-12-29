#!/usr/bin/env python3
# -----------------------------------------------------------------------------
# collect_ppa.py -- summarize LibreLane/OpenLane2 final metrics into a PPA
# table (markdown) for the IHP SG13G2 conv1d_asic_top implementation.
#
# Usage: python3 collect_ppa.py results/*final*/*.json --out results/ppa.md
# Keys follow OpenLane2/LibreLane final metrics JSON naming; unknown keys are
# skipped so the script tolerates version differences.
# -----------------------------------------------------------------------------
import argparse
import glob
import json
import sys

KEYS = {
    "area": ["area__die", "design__area", "area__core"],
    "cells": ["design__instance__count"],
    "density": ["design__instance__utilization", "design__instance__area__utilization"],
    "setup_ws": ["timing__setup__ws", "timing__setup__ws__corner:max"],
    "setup_tns": ["timing__setup__tns", "timing__setup__tns__corner:max"],
    "hold_ws": ["timing__hold__ws", "timing__hold__ws__corner:min"],
    "power_total": ["power__total", "power__total__corner:max"],
    "power_leak": ["power__leakage_"],
    "drc": ["design__instance__displacement__drc", "drc__count", "magic__drc_count"],
}


def first_of(metrics, names):
    for n in names:
        for k, v in metrics.items():
            if k.startswith(n):
                return v
    return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("files", nargs="+")
    ap.add_argument("--out", default=None)
    args = ap.parse_args()

    rows = []
    for f in args.files:
        for path in glob.glob(f):
            try:
                data = json.load(open(path))
            except Exception as e:
                print(f"skip {path}: {e}", file=sys.stderr)
                continue
            if isinstance(data, list):          # some flows wrap in a list
                data = data[-1] if data else {}
            row = {"run": path}
            for label, keys in KEYS.items():
                row[label] = first_of(data, keys)
            rows.append(row)

    if not rows:
        sys.exit("no metrics parsed")

    cols = ["run"] + list(KEYS.keys())
    lines = ["| " + " | ".join(cols) + " |",
             "|" + "|".join(["---"] * len(cols)) + "|"]
    for r in rows:
        lines.append("| " + " | ".join(
            (f"{r[c]:.4g}" if isinstance(r[c], float) else str(r[c]))
            for c in cols) + " |")

    out = "\n".join(lines) + "\n"
    if args.out:
        open(args.out, "w").write(out)
        print(f"wrote {args.out}")
    else:
        print(out)


if __name__ == "__main__":
    main()
