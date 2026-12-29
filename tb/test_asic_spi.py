# -----------------------------------------------------------------------------
# test_asic_spi.py -- cocotb test for conv1d_asic_top (SPI-wrapped accelerator)
# Project : riscv-1dcnn-soc-sg13g2
#
# Exercises the full SPI protocol against the wrapped conv1d_accel:
#   1. SPI register writes: CFG, weights (tap-major), input, CTRL start
#   2. Pipelined SPI reads: STATUS polling until done, CYCLE_CNT, outputs
#   3. Bit-exact comparison of all 4 channels against the golden Q1.15 model
# -----------------------------------------------------------------------------
import os
import random
import sys

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly

REPO = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
sys.path.insert(0, REPO)

from sw_model.golden_conv1d import q15_conv1d  # noqa: E402

# register word addresses (offset >> 2)
A_CTRL, A_STATUS, A_CFG = 0x00, 0x01, 0x02
A_CYCLE, A_IN, A_WEIGHT, A_OUT_ADDR, A_OUT_DATA = 0x03, 0x04, 0x05, 0x06, 0x07


class SpiMaster:
    """32-bit-frame SPI master BFM, mode 0, MSB first, sclk = clk/4."""

    def __init__(self, dut):
        self.dut = dut
        self.clk = dut.clk

    async def begin(self):
        """Assert chip select (active low) and give the 2FF sync a moment."""
        self.dut.spi_cs_n.value = 0
        for _ in range(4):
            await RisingEdge(self.clk)

    async def end(self):
        self.dut.spi_cs_n.value = 1
        for _ in range(4):
            await RisingEdge(self.clk)

    async def _bit(self, mosi):
        # sclk low >=2 clk, high >=3 clk (slave requires SCLK >= CLK/4).
        # The slave shifts MISO out on the detected FALL edge and samples
        # MOSI on the detected RISE edge (both in the clk domain), so the
        # master samples MISO right after the slave's rise detection.
        d = self.dut
        await RisingEdge(self.clk)               # A
        d.spi_sclk.value = 0
        d.spi_mosi.value = mosi
        await RisingEdge(self.clk)               # B: slave fall-detect/shift
        await RisingEdge(self.clk)               # C
        d.spi_sclk.value = 1
        await RisingEdge(self.clk)               # D: slave syncs high
        await RisingEdge(self.clk)               # E: slave rise-detect/capture
        await ReadOnly()
        miso = int(d.spi_miso.value)             # sample for THIS bit
        await RisingEdge(self.clk)               # F
        d.spi_sclk.value = 0
        return miso

    async def frame(self, rw, addr, data24, probe_bits=None, probe=None):
        """Send one 32-bit frame; returns the 24-bit miso field."""
        word = (rw << 31) | ((addr & 0x7F) << 24) | (data24 & 0xFFFFFF)
        miso = 0
        for i in range(32):
            miso = (miso << 1) | (await self._bit((word >> (31 - i)) & 1))
            if probe_bits and i in probe_bits and probe:
                await probe(i)
        return (miso >> 8) & 0xFFFFFF   # 24 data bits + 8 trailing zeros

    async def write_reg(self, addr, data24):
        await self.frame(0, addr, data24)

    async def read_reg(self, addr):
        """Pipelined read: command frame, then dummy frame that returns
        the data of the address given in the previous frame."""
        await self.frame(1, addr, 0)
        return await self.frame(1, addr, 0)      # carries addr(N-1) = addr


async def reset(dut):
    dut.rst_n.value = 0
    dut.spi_cs_n.value = 1
    dut.spi_sclk.value = 1
    dut.spi_mosi.value = 0
    for _ in range(6):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    for _ in range(4):
        await RisingEdge(dut.clk)


@cocotb.test()
async def test_spi_registers(dut):
    """Debug: write CFG/WEIGHT via SPI, read back through the pipeline."""
    cocotb.start_soon(Clock(dut.clk, 10, units="ns").start())
    await reset(dut)
    spi = SpiMaster(dut)
    await spi.begin()

    # internal probes (requires --public-flat-rw build; skip silently if not)
    probes = {}
    for nm in ("m_state_q", "req_rd_q", "req_wr_q", "rd_data_q", "bitcnt_q",
               "frame_commit_q", "rx_shift_q", "sclk_rise", "rd_early_q"):
        try:
            probes[nm] = dut._id(nm, None, extended=False)
        except Exception:
            try:
                probes[nm] = getattr(dut, nm)
            except Exception:
                pass

    async def show(tag):
        for nm, h in probes.items():
            try:
                dut._log.info(f"  {tag} {nm} = {int(h.value)}")
            except Exception:
                pass

    await spi.write_reg(A_CFG, (5 << 8) | 64)
    await show("after-CFG-write")
    async def bitprobe(i):
        def g(n):
            try:
                return int(getattr(dut, n).value)
            except Exception:
                return -1
        dut._log.info(
            f"  bit{i}: bitcnt={g('bitcnt_q')} rx31={g('rx_shift_q')>>31} "
            f"rx={g('rx_shift_q'):#010x} req_rd={g('req_rd_q')} "
            f"state={g('m_state_q')} canq={g('m_can_queue') if g('m_can_queue')>=0 else '?'} "
            f"rise={g('sclk_rise')} early={g('rd_early_q')}")

    m1 = await spi.frame(1, A_CFG, 0, probe_bits={7, 8, 9, 10}, probe=bitprobe)
    await show("after-readframe-1")
    m2 = await spi.frame(1, A_CFG, 0)
    await show("after-readframe-2")
    m3 = await spi.frame(1, A_CFG, 0)
    await show("after-readframe-3")
    dut._log.info(f"miso frames: m1={m1:#08x} m2={m2:#08x} m3={m3:#08x}")

    await spi.write_reg(A_WEIGHT, 0x123456)
    wp = await spi.read_reg(A_WEIGHT)
    dut._log.info(f"WEIGHT wptr readback = {wp:#08x} (expect 1)")

    await spi.write_reg(A_CTRL, 0x1)  # start (cfg invalid: K>N? N=64,K=5 ok)
    for i in range(6):
        st = await spi.read_reg(A_STATUS)
        dut._log.info(f"STATUS[{i}] = {st:#08x}")

    cyc = await spi.read_reg(A_CYCLE)
    dut._log.info(f"CYCLE_CNT = {cyc:#08x}")
    await spi.end()


@cocotb.test()
async def test_spi_full_conv(dut):
    """Program a conv via SPI, run it, read back results bit-exactly."""
    cocotb.start_soon(Clock(dut.clk, 10, units="ns").start())
    await reset(dut)
    spi = SpiMaster(dut)
    await spi.begin()

    rng = random.Random(31337)
    n, k = 64, 5
    x = [rng.randint(-20000, 20000) for _ in range(n)]
    w = [[rng.randint(-8000, 8000) for _ in range(k)] for _ in range(4)]

    await spi.write_reg(A_CFG, ((k & 0xF) << 8) | (n & 0xFF))
    for kk in range(k):
        for c in range(4):
            await spi.write_reg(A_WEIGHT, int(w[c][kk]) & 0xFFFFFF)
    for v in x:
        await spi.write_reg(A_IN, int(v) & 0xFFFFFF)
    await spi.write_reg(A_CTRL, 0x1)             # start

    # poll STATUS via pipelined reads
    for _ in range(2000):
        st = await spi.read_reg(A_STATUS)
        if st & 0x2:
            break
    assert st & 0x2, "accelerator never signalled done over SPI"

    cyc = await spi.read_reg(A_CYCLE)
    dut._log.info(f"SPI: done, CYCLE_CNT={cyc}")

    # read back all outputs: write OUT_ADDR, then 2 read frames (2nd carries
    # the OUT_DATA value of the address programmed one frame earlier)
    import numpy as np
    exp = q15_conv1d(np.array(x, dtype=np.int64),
                     np.array(w, dtype=np.int64))
    mismatches = 0
    for idx in range((n - k + 1) * 4):
        await spi.write_reg(A_OUT_ADDR, idx)
        val = await spi.read_reg(A_OUT_DATA)
        want = int(exp[idx // 4, idx % 4]) & 0xFFFF
        got = val & 0xFFFF
        if got != want:
            mismatches += 1
            if mismatches <= 3:
                dut._log.error(
                    f"out[{idx}] got {got:#06x} want {want:#06x}")
    assert mismatches == 0, f"{mismatches} SPI output mismatches"
    await spi.end()
    dut._log.info("SPI wrapper full-conv PASS (bit-exact vs golden)")
