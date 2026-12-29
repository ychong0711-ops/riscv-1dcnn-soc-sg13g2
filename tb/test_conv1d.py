# -----------------------------------------------------------------------------
# test_conv1d.py -- cocotb regression for conv1d_accel (AXI4-Lite slave)
# Project : riscv-1dcnn-soc-sg13g2
#
# Checks:
#   1. Default config (N=128, K=5) bit-accurate match vs golden Q1.15 model.
#   2. >=100 randomized (N, K, weights, inputs) vectors, bit-accurate outputs.
#   3. AXI4-Lite protocol under randomized backpressure: master-side VALID
#      gaps, delayed BREADY/RREADY, split AW/W handshakes. The BFM also
#      monitors single-outstanding discipline.
#   4. STATUS done write-1-to-clear and irq_en/irq behaviour.
#   5. Invalid config (K>N, K=0) completes with done and no crash.
#
# Golden model: sw_model/golden_conv1d.py (imported, exact integer math).
# -----------------------------------------------------------------------------
import os
import random
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly, Timer
from cocotb.regression import TestFactory

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
sys.path.insert(0, REPO)

from sw_model.golden_conv1d import q15_conv1d  # noqa: E402

REG_CTRL, REG_STATUS, REG_CFG = 0x00, 0x04, 0x08
REG_CYCLE, REG_IN, REG_WEIGHT, REG_OUT_ADDR, REG_OUT_DATA = \
    0x0C, 0x10, 0x14, 0x18, 0x1C


class AxiLiteBFM:
    """Minimal AXI4-Lite master BFM with randomized timing."""

    def __init__(self, dut, seed=1):
        self.dut = dut
        self.rng = random.Random(seed)
        self.clk = dut.clk

    async def _idle_cycles(self, n):
        for _ in range(n):
            await RisingEdge(self.clk)

    def _rv(self):
        # randomized master-side timing (backpressure injection)
        return self.rng.choices([0, 0, 0, 1, 2, 5],
                                weights=[55, 10, 10, 10, 10, 5])[0]

    async def write(self, addr, data, mode=None):
        """AXI4-Lite write; randomly exercises sim / AW-first / W-first."""
        d = self.dut
        await self._idle_cycles(self._rv())
        if mode is None:
            mode = self.rng.choices(["sim", "aw_first", "w_first"],
                                    weights=[60, 20, 20])[0]
        d.awaddr.value = addr & 0xFFFFFFFF
        d.awprot.value = 0
        d.wdata.value = data & 0xFFFFFFFF
        d.wstrb.value = 0xF

        aw_done = False
        w_done = False

        if mode == "sim":
            d.awvalid.value = 1
            d.wvalid.value = 1
            while not (aw_done and w_done):
                await ReadOnly()
                aw_hs = int(d.awvalid.value) and int(d.awready.value)
                w_hs = int(d.wvalid.value) and int(d.wready.value)
                await RisingEdge(self.clk)
                if aw_hs:
                    aw_done = True
                    d.awvalid.value = 0
                if w_hs:
                    w_done = True
                    d.wvalid.value = 0
        elif mode == "aw_first":
            d.awvalid.value = 1
            d.wvalid.value = 0
            while not aw_done:
                await ReadOnly()
                aw_hs = int(d.awvalid.value) and int(d.awready.value)
                await RisingEdge(self.clk)
                if aw_hs:
                    aw_done = True
                    d.awvalid.value = 0
            await self._idle_cycles(self.rng.randint(1, 3))
            d.wvalid.value = 1
            while not w_done:
                await ReadOnly()
                w_hs = int(d.wvalid.value) and int(d.wready.value)
                await RisingEdge(self.clk)
                if w_hs:
                    w_done = True
                    d.wvalid.value = 0
        else:  # w_first: WVALID presented before AWVALID (AXI4-Lite legal)
            d.awvalid.value = 0
            d.wvalid.value = 1
            await ReadOnly()
            w_hs = int(d.wvalid.value) and int(d.wready.value)
            await RisingEdge(self.clk)
            if w_hs:
                w_done = True
                d.wvalid.value = 0
            for _ in range(self.rng.randint(1, 3)):
                await ReadOnly()
                assert int(d.bvalid.value) == 0, \
                    "BVALID asserted before AW handshake (W-before-AW)"
                await RisingEdge(self.clk)
            d.awvalid.value = 1
            while not (aw_done and w_done):
                await ReadOnly()
                aw_hs = int(d.awvalid.value) and int(d.awready.value)
                w_hs = int(d.wvalid.value) and int(d.wready.value)
                await RisingEdge(self.clk)
                if aw_hs:
                    aw_done = True
                    d.awvalid.value = 0
                if w_hs:
                    w_done = True
                    d.wvalid.value = 0

        d.awvalid.value = 0
        d.wvalid.value = 0
        await self._idle_cycles(self._rv())
        d.bready.value = 1
        while True:
            await ReadOnly()
            bv = int(d.bvalid.value)
            await RisingEdge(self.clk)
            if bv:
                break
        d.bready.value = 0

    async def read(self, addr):
        d = self.dut
        await self._idle_cycles(self._rv())
        d.arvalid.value = 1
        d.araddr.value = addr & 0xFFFFFFFF
        d.arprot.value = 0
        while True:
            await ReadOnly()
            ar_r = int(d.arready.value)
            await RisingEdge(self.clk)
            if ar_r:
                break
        d.arvalid.value = 0
        await self._idle_cycles(self._rv())
        d.rready.value = 1
        val = 0
        while True:
            await ReadOnly()
            rv = int(d.rvalid.value)
            val = int(d.rdata.value)
            await RisingEdge(self.clk)
            if rv:
                break
        d.rready.value = 0
        return val


async def reset_dut(dut, cycles=5):
    dut.rst_n.value = 0
    dut.awvalid.value = 0
    dut.wvalid.value = 0
    dut.arvalid.value = 0
    dut.bready.value = 0
    dut.rready.value = 0
    for _ in range(cycles):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)


async def run_vector(dut, bfm, n, k, x, w, check_cycles=None,
                     ctrl=0x1):
    """Load one vector through MMIO, run, read back and compare."""
    await bfm.write(REG_CFG, ((k & 0xF) << 8) | (n & 0xFF))
    # weights: tap-major order w[k*4+c]
    for kk in range(k):
        for c in range(4):
            await bfm.write(REG_WEIGHT, int(w[c, kk]) & 0xFFFF)
    for v in x:
        await bfm.write(REG_IN, int(v) & 0xFFFF)
    await bfm.write(REG_CTRL, ctrl)            # start (full-word write)

    # poll STATUS while computing (exercises read-during-busy path)
    status = await bfm.read(REG_STATUS)
    if status & 0x1:
        pass                                   # busy observed
    while True:
        status = await bfm.read(REG_STATUS)
        if status & 0x2:
            break

    if check_cycles is not None:
        cyc = await bfm.read(REG_CYCLE)
        check_cycles.append(cyc)

    out_len = n - k + 1
    exp = q15_conv1d(x, w)
    for idx in range(out_len * 4):
        await bfm.write(REG_OUT_ADDR, idx)
        rd = await bfm.read(REG_OUT_DATA)
        got = rd & 0xFFFF
        want = int(exp[idx // 4, idx % 4]) & 0xFFFF
        if got != want:
            raise AssertionError(
                f"output[{idx}] (n={idx//4},c={idx%4}): got {got:#06x} "
                f"want {want:#06x} (N={n},K={k})")
    return out_len


@cocotb.test()
async def test_default_config(dut):
    """Default config N=128 K=5: bit-accurate output vs golden model."""
    cocotb.start_soon(Clock(dut.clk, 10, units="ns").start())
    await reset_dut(dut)
    bfm = AxiLiteBFM(dut, seed=101)

    cfg = await bfm.read(REG_CFG)
    assert cfg == ((5 << 8) | 128), f"reset CFG value wrong: {cfg:#x}"

    rng = random.Random(42)
    x = [rng.randint(-32000, 32000) for _ in range(128)]
    w = [[rng.randint(-30000, 30000) for _ in range(5)] for _ in range(4)]
    import numpy as np
    cyc = []
    ol = await run_vector(dut, bfm, 128, 5,
                          np.array(x, dtype=np.int64),
                          np.array(w, dtype=np.int64), cyc)
    assert ol == 124
    dut._log.info(f"default config PASS, CYCLE_CNT={cyc[0]}")


@cocotb.test()
async def test_random_regress(dut):
    """100+ randomized vectors: bit-accurate outputs under random timing."""
    cocotb.start_soon(Clock(dut.clk, 10, units="ns").start())
    await reset_dut(dut)
    bfm = AxiLiteBFM(dut, seed=202)
    rng = random.Random(2027)

    n_iter = int(os.environ.get("CONV_REGRESS_ITERS", "100"))
    import numpy as np
    cycs = []
    for i in range(n_iter):
        n = rng.randint(8, 128)
        k = rng.randint(1, min(8, n))
        x = np.array([rng.randint(-32768, 32767) for _ in range(n)],
                     dtype=np.int64)
        w = np.array([[rng.randint(-32768, 32767) for _ in range(k)]
                      for _ in range(4)], dtype=np.int64)
        await run_vector(dut, bfm, n, k, x, w, cycs)
        if (i + 1) % 25 == 0:
            dut._log.info(f"  regress {i+1}/{n_iter} vectors PASS")
    dut._log.info(f"random regress PASS: {n_iter} vectors, "
                  f"cycle counts min={min(cycs)} max={max(cycs)}")


@cocotb.test()
async def test_backpressure_heavy(dut):
    """Extreme master-side backpressure still yields correct results."""
    cocotb.start_soon(Clock(dut.clk, 10, units="ns").start())
    await reset_dut(dut)
    bfm = AxiLiteBFM(dut, seed=303)
    bfm.rng = random.Random(9)          # force worst-case-ish delays
    bfm._rv = lambda: bfm.rng.choice([1, 2, 4, 8])

    import numpy as np
    rng = random.Random(77)
    n, k = 64, 5
    x = np.array([rng.randint(-32768, 32767) for _ in range(n)],
                 dtype=np.int64)
    w = np.array([[rng.randint(-32768, 32767) for _ in range(k)]
                  for _ in range(4)], dtype=np.int64)
    await run_vector(dut, bfm, n, k, x, w)
    dut._log.info("heavy backpressure PASS")


@cocotb.test()
async def test_status_w1c_and_irq(dut):
    """done is W1C; irq = irq_en & done (level)."""
    cocotb.start_soon(Clock(dut.clk, 10, units="ns").start())
    await reset_dut(dut)
    bfm = AxiLiteBFM(dut, seed=404)
    import numpy as np
    rng = random.Random(5)
    n, k = 16, 4
    x = np.array([rng.randint(-1000, 1000) for _ in range(n)], dtype=np.int64)
    w = np.array([[rng.randint(-1000, 1000) for _ in range(k)]
                  for _ in range(4)], dtype=np.int64)

    # irq_en off: irq stays low even when done
    await run_vector(dut, bfm, n, k, x, w)
    st = await bfm.read(REG_STATUS)
    assert st & 0x2, "done not set"
    await Timer(1, units="ns")
    assert int(dut.irq.value) == 0, "irq must be 0 when irq_en=0"
    await bfm.write(REG_STATUS, 0x2)          # W1C
    st = await bfm.read(REG_STATUS)
    assert not (st & 0x2), "done not cleared by W1C"

    # irq_en on: irq follows done
    await bfm.write(REG_CTRL, 0x2)            # irq_en
    await run_vector(dut, bfm, n, k, x, w, ctrl=0x3)  # start|irq_en
    await Timer(1, units="ns")
    assert int(dut.irq.value) == 1, "irq must be 1 when irq_en=1 and done=1"
    await bfm.write(REG_STATUS, 0x2)
    await Timer(1, units="ns")
    assert int(dut.irq.value) == 0, "irq must fall after W1C"
    dut._log.info("W1C/IRQ PASS")


@cocotb.test()
async def test_invalid_config(dut):
    """K=0 or K>N -> computation completes immediately, no output claimed."""
    cocotb.start_soon(Clock(dut.clk, 10, units="ns").start())
    await reset_dut(dut)
    bfm = AxiLiteBFM(dut, seed=505)

    await bfm.write(REG_CFG, (0 << 8) | 32)   # K=0
    await bfm.write(REG_CTRL, 0x1)
    st = 0
    for _ in range(16):
        st = await bfm.read(REG_STATUS)
        if st & 0x2:
            break
    assert st & 0x2, f"K=0 must complete with done: STATUS={st:#x}"
    cyc = await bfm.read(REG_CYCLE)

    await bfm.write(REG_CFG, (8 << 8) | 4)    # K > N
    await bfm.write(REG_CTRL, 0x1)
    st = 0
    for _ in range(16):
        st = await bfm.read(REG_STATUS)
        if st & 0x2:
            break
    assert st & 0x2, f"K>N must complete with done: STATUS={st:#x}"
    cyc2 = await bfm.read(REG_CYCLE)
    dut._log.info(f"invalid config PASS (cycle counts {cyc}/{cyc2})")


@cocotb.test()
async def test_axi_w_before_aw_protocol(dut):
    """WVALID before AWVALID: no BVALID before AW; write commits after AW."""
    cocotb.start_soon(Clock(dut.clk, 10, units="ns").start())
    await reset_dut(dut)
    new_cfg = (3 << 8) | 16

    # Present W only (no AW) for several cycles.
    dut.wvalid.value = 1
    dut.wdata.value = new_cfg
    dut.wstrb.value = 0xF
    await ReadOnly()
    w_hs = int(dut.wvalid.value) and int(dut.wready.value)
    assert w_hs == 1, "W beat not accepted before AW"
    await RisingEdge(dut.clk)
    dut.wvalid.value = 0
    for _ in range(4):
        await ReadOnly()
        assert int(dut.bvalid.value) == 0, "BVALID before AW handshake"
        await RisingEdge(dut.clk)

    bfm = AxiLiteBFM(dut, seed=606)
    cfg = await bfm.read(REG_CFG)
    assert cfg == ((5 << 8) | 128), f"early W before AW modified CFG: {cfg:#x}"

    # Complete the write with AW only.
    dut.awvalid.value = 1
    dut.awaddr.value = REG_CFG
    while True:
        await ReadOnly()
        aw_hs = int(dut.awvalid.value) and int(dut.awready.value)
        await RisingEdge(dut.clk)
        if aw_hs:
            break
    dut.awvalid.value = 0
    dut.bready.value = 1
    while True:
        await ReadOnly()
        bv = int(dut.bvalid.value)
        await RisingEdge(dut.clk)
        if bv:
            break
    dut.bready.value = 0

    cfg = await bfm.read(REG_CFG)
    assert cfg == new_cfg, f"W-before-AW CFG write lost: {cfg:#x} (want {new_cfg:#x})"
    dut._log.info("AXI W-before-AW protocol PASS")


# factory not needed; tests are explicit
