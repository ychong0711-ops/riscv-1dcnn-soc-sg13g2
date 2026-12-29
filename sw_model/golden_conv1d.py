#!/usr/bin/env python3
# -----------------------------------------------------------------------------
# golden_conv1d.py -- Golden model for the Q1.15 1D-CNN accelerator
# Project : riscv-1dcnn-soc-sg13g2
#
# Implements TWO models:
#   1. float32 reference  (NumPy conv, ReLU)         -- algorithmic reference
#   2. Q1.15 fixed point  (exact integer emulation)  -- bit-accurate RTL twin
#
# Q1.15 semantics (MUST match rtl/accel/conv1d_accel.sv exactly):
#   acc  = sum_k( int(w[k]) * int(x[k]) )          # raw 32-bit products
#   y    = acc >> 15                               # floor (arith shift)
#   y    = sat16(y)                                # clamp to [-32768, 32767]
#   out  = max(y, 0)                               # ReLU
#
# Usage:
#   python3 golden_conv1d.py --selftest          # quantization error report
#   python3 golden_conv1d.py --gen-vectors       # write vectors/ + vectors.h
# -----------------------------------------------------------------------------
import argparse
import json
import math
import os
import struct

import numpy as np

Q15_ONE = 32768
INT16_MIN, INT16_MAX = -32768, 32767


def sat16(v: int) -> int:
    return INT16_MIN if v < INT16_MIN else (INT16_MAX if v > INT16_MAX else v)


def float_conv1d(x: np.ndarray, w: np.ndarray) -> np.ndarray:
    """float32 reference: x (N,), w (C, K) -> out (out_len, C) with ReLU."""
    xf = x.astype(np.float32)
    wf = w.astype(np.float32)
    C, K = wf.shape
    out_len = len(xf) - K + 1
    outs = np.zeros((out_len, C), dtype=np.float32)
    for n in range(out_len):
        for c in range(C):
            outs[n, c] = np.float32(np.dot(wf[c], xf[n:n + K]))
    return np.maximum(outs, 0.0)          # ReLU


def q15_quantize(a: np.ndarray) -> np.ndarray:
    """float -> Q1.15 int16 with round-half-to-even, saturated."""
    q = np.rint(a.astype(np.float64) * Q15_ONE).astype(np.int64)
    return np.clip(q, INT16_MIN, INT16_MAX).astype(np.int16)


def q15_conv1d(x: np.ndarray, w: np.ndarray) -> np.ndarray:
    """Bit-accurate Q1.15 conv: x (N,) int16, w (C, K) int16 -> (out_len, C)."""
    C, K = w.shape
    out_len = len(x) - K + 1
    outs = np.zeros((out_len, C), dtype=np.int64)
    for n in range(out_len):
        for c in range(C):
            acc = 0
            for k in range(K):
                acc += int(w[c, k]) * int(x[n + k])
            y = acc >> 15                  # Python >> on negatives = floor
            outs[n, c] = max(sat16(y), 0)  # saturate then ReLU
    return outs.astype(np.int16)


def quantization_report(n_cases: int = 8, seed: int = 2026) -> dict:
    """Compare float32 vs Q1.15 model on random Q1.15-quantized signals."""
    rng = np.random.default_rng(seed)
    rel_mse_all, mae_all = [], []
    for _ in range(n_cases):
        N, K, C = 128, 5, 4
        # smooth-ish signal similar to vibration/biomedical time series
        t = np.linspace(0, 4 * math.pi, N)
        x = 0.25 + 0.6 * np.sin(t) + 0.3 * np.sin(3.1 * t + 0.7) \
            + rng.normal(0, 0.15, N)
        w = rng.normal(0, 0.4, (C, K))
        # Q1.15 output headroom: |dot| <= x_peak * sum|w_c| must stay < 1,
        # so scale inputs to peak 0.9 and L1-normalize each kernel channel.
        xq = q15_quantize(x / (np.max(np.abs(x)) + 1e-9) * 0.9)
        wl = np.abs(w).sum(axis=1, keepdims=True) + 1e-9
        wq = q15_quantize(w / wl)
        fl = float_conv1d(xq.astype(np.float32) / Q15_ONE,
                          wq.astype(np.float32) / Q15_ONE)
        fx = q15_conv1d(xq, wq).astype(np.float64) / Q15_ONE
        err = fx - fl
        denom = np.sum(fl ** 2) + 1e-12
        rel_mse_all.append(float(np.sum(err ** 2) / denom))
        mae_all.append(float(np.mean(np.abs(err))))
    return {"relative_mse_mean": float(np.mean(rel_mse_all)),
            "relative_mse_max": float(np.max(rel_mse_all)),
            "mae_mean_q15": float(np.mean(mae_all)),
            "n_cases": n_cases,
            "note": ("acceptance criterion: mean relative MSE < 1%; max is "
                     "reported but may exceed 1% when an output tap cancels "
                     "to near zero (denominator -> 0)")}


# -----------------------------------------------------------------------------
# Test vector generation (RTL + firmware regression)
# -----------------------------------------------------------------------------
def gen_vectors(out_dir: str, n_fixed: int = 1, n_random: int = 120,
                seed: int = 7) -> dict:
    """
    n_fixed : vectors with the default config N=128, K=5 (used by the
              firmware benchmark, written to vectors/vectors.h)
    n_random: randomized N in [8,128], K in [1,8] (cocotb regression)
    """
    os.makedirs(out_dir, exist_ok=True)
    rng = np.random.default_rng(seed)
    manifest = []

    cases = []
    for i in range(n_fixed):
        # Headroom-safe benchmark vector: the firmware software model
        # accumulates raw products in int32 (Q2.30), so we keep
        # |acc| <= x_peak * sum|w_c| * 2^30 < 2^31 (no saturation, no
        # overflow anywhere). Full-range corner cases are covered by the
        # random regression vectors against the 40-bit RTL accumulator.
        xr = rng.normal(0, 0.4, 128) + 0.25
        wr = rng.normal(0, 0.4, (4, 5))
        xq = q15_quantize(xr / (np.max(np.abs(xr)) + 1e-9) * 0.9)
        wl = np.abs(wr).sum(axis=1, keepdims=True) + 1e-9
        wq = q15_quantize(wr / wl)
        peak_acc = int(np.max(np.abs(xq))) * \
            int(np.abs(wq).sum(axis=1).max())   # per-channel L1 bound
        assert peak_acc < (1 << 31), \
            f"fixed{i}: int32 SW accumulation would overflow ({peak_acc})"
        cases.append({"id": f"fixed{i}", "N": 128, "K": 5,
                      "x": xq.astype(np.int64), "w": wq.astype(np.int64)})
    for i in range(n_random):
        N = int(rng.integers(8, 129))
        K = int(rng.integers(1, min(8, N - 1) + 1))
        cases.append({"id": f"rand{i}", "N": N, "K": K,
                      "x": rng.integers(-32000, 32000, N, dtype=np.int64),
                      "w": rng.integers(-30000, 30000, (4, K), dtype=np.int64)})

    for case in cases:
        N, K = case["N"], case["K"]
        x, w = case["x"].astype(np.int16), case["w"].astype(np.int16)
        exp = q15_conv1d(x, w)                      # (out_len, 4)
        out_len = N - K + 1
        assert exp.shape == (out_len, 4)

        base = os.path.join(out_dir, case["id"])
        # input hex (one 16-bit word per line)
        with open(base + "_in.hex", "w") as f:
            f.write("\n".join(f"{int(v) & 0xFFFF:04x}" for v in x) + "\n")
        # weight hex, TAP-MAJOR order (matches accelerator WEIGHT write order)
        w_tap_major = [int(w[c, k]) for k in range(K) for c in range(4)]
        with open(base + "_w.hex", "w") as f:
            f.write("\n".join(f"{v & 0xFFFF:04x}" for v in w_tap_major) + "\n")
        # expected output hex, one Q1.15 channel result per line,
        # flat index order n*4+c (matches accelerator OUT_ADDR indexing)
        with open(base + "_exp.hex", "w") as f:
            for n in range(out_len):
                for c in range(4):
                    f.write(f"{int(exp[n, c]) & 0xFFFF:04x}\n")
        manifest.append({"id": case["id"], "N": N, "K": K,
                         "out_len": out_len})

    # C header for firmware (fixed case 0)
    c0 = cases[0]
    x, w = c0["x"].astype(np.int16), c0["w"].astype(np.int16)
    exp = q15_conv1d(x, w)
    with open(os.path.join(out_dir, "vectors.h"), "w") as f:
        f.write("// AUTO-GENERATED by sw_model/golden_conv1d.py -- do not edit\n")
        f.write("#ifndef VECTORS_H\n#define VECTORS_H\n\n")
        f.write("#define BENCH_N %d\n#define BENCH_K %d\n" % (c0["N"], c0["K"]))
        f.write("#define BENCH_OUT_LEN %d\n\n" % (c0["N"] - c0["K"] + 1))
        f.write("// input samples, Q1.15\n")
        f.write("static const short bench_input[%d] = {\n" % c0["N"])
        f.write(",\n".join("    %d" % int(v) for v in x))
        f.write("\n};\n\n// kernel weights, TAP-MAJOR order w[k*4+c] (MMIO order)\n")
        wm = [int(w[c, k]) for k in range(c0["K"]) for c in range(4)]
        f.write("static const short bench_weights[%d] = {\n" % len(wm))
        f.write(",\n".join("    %d" % v for v in wm))
        f.write("\n};\n\n// golden expected output, flat index n*4+c "
                "(matches OUT_ADDR)\n")
        ol = c0["N"] - c0["K"] + 1
        f.write("static const short bench_expected[%d] = {\n" % (ol * 4))
        f.write(",\n".join("    %d" % int(exp[n, c])
                           for n in range(ol) for c in range(4)))
        f.write("\n};\n\n#endif // VECTORS_H\n")

    with open(os.path.join(out_dir, "manifest.json"), "w") as f:
        json.dump({"seed": seed, "cases": manifest}, f, indent=1)
    return {"n_cases": len(cases), "out_dir": out_dir}


def main():
    ap = argparse.ArgumentParser(description="Q1.15 1D-CNN golden model")
    ap.add_argument("--selftest", action="store_true")
    ap.add_argument("--gen-vectors", action="store_true")
    ap.add_argument("--out-dir", default=os.path.join(
        os.path.dirname(os.path.abspath(__file__)), "vectors"))
    ap.add_argument("--seed", type=int, default=7)
    args = ap.parse_args()

    if args.selftest:
        rep = quantization_report()
        print("== float32 vs Q1.15 quantization error ==")
        for k, v in rep.items():
            print(f"  {k}: {v}")
        assert rep["relative_mse_mean"] < 0.01, "relative MSE exceeds 1%"
        print("  PASS: mean relative MSE < 1%")
    if args.gen_vectors:
        rep = gen_vectors(args.out_dir, seed=args.seed)
        print(f"generated {rep['n_cases']} vector sets in {rep['out_dir']}")
    if not (args.selftest or args.gen_vectors):
        ap.print_help()


if __name__ == "__main__":
    main()
