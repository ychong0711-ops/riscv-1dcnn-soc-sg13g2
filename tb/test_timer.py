# -----------------------------------------------------------------------------
# test_timer.py -- cocotb tests for the Timer AXI4-Lite slave
# Project : riscv-1dcnn-soc-sg13g2
#
# Checks:
#   - counter increments while enabled
#   - CTRL clear (bit 1, byte lane 0) resets the counter with WSTRB=0x1
#   - CTRL enable/disable honours byte strobes
#   - WVALID-before-AWVALID: BVALID waits for AW, and the early W commits
# -----------------------------------------------------------------------------
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly

REG_CTRL, REG_VALUE = 0x00, 0x04


async def init_dut(dut):
    cocotb.start_soon(Clock(dut.clk, 10, units="ns").start())
    for f in ("awvalid", "wvalid", "arvalid", "bready", "rready"):
        getattr(dut, f).value = 0
    dut.awaddr.value = 0
    dut.wdata.value = 0
    dut.wstrb.value = 0
    dut.araddr.value = 0
    dut.rst_n.value = 0
    for _ in range(4):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)


async def axi_write(dut, addr, data, wstrb=0xF):
    dut.awvalid.value = 1
    dut.awaddr.value = addr
    dut.wvalid.value = 1
    dut.wdata.value = data
    dut.wstrb.value = wstrb
    aw_done = w_done = False
    while not (aw_done and w_done):
        await ReadOnly()
        aw_hs = int(dut.awvalid.value) and int(dut.awready.value)
        w_hs = int(dut.wvalid.value) and int(dut.wready.value)
        await RisingEdge(dut.clk)
        if aw_hs:
            aw_done = True
            dut.awvalid.value = 0
        if w_hs:
            w_done = True
            dut.wvalid.value = 0
    dut.bready.value = 1
    while True:
        await ReadOnly()
        bv = int(dut.bvalid.value)
        await RisingEdge(dut.clk)
        if bv:
            break
    dut.bready.value = 0


async def axi_read(dut, addr):
    dut.arvalid.value = 1
    dut.araddr.value = addr
    while True:
        await ReadOnly()
        ar_hs = int(dut.arvalid.value) and int(dut.arready.value)
        await RisingEdge(dut.clk)
        if ar_hs:
            break
    dut.arvalid.value = 0
    dut.rready.value = 1
    val = 0
    while True:
        await ReadOnly()
        rv = int(dut.rvalid.value)
        val = int(dut.rdata.value)
        await RisingEdge(dut.clk)
        if rv:
            break
    dut.rready.value = 0
    return val


@cocotb.test()
async def test_timer_count_and_clear(dut):
    """Timer counts; CTRL clear with WSTRB=0x1 (byte lane 0) resets it."""
    await init_dut(dut)
    for _ in range(50):
        await RisingEdge(dut.clk)
    v0 = await axi_read(dut, REG_VALUE)
    v1 = await axi_read(dut, REG_VALUE)
    assert v1 > v0, f"timer is not counting: {v0} -> {v1}"

    await axi_write(dut, REG_CTRL, 0x2, wstrb=0x1)
    v2 = await axi_read(dut, REG_VALUE)
    assert v2 < 20, f"timer clear with WSTRB=0x1 failed: before={v1}, after={v2}"
    dut._log.info(f"timer clear PASS: {v1} -> {v2}")


@cocotb.test()
async def test_timer_enable_strobe(dut):
    """CTRL enable/disable obeys byte lane 0 strobes."""
    await init_dut(dut)
    await axi_write(dut, REG_CTRL, 0x0, wstrb=0x1)     # disable
    a = await axi_read(dut, REG_VALUE)
    for _ in range(10):
        await RisingEdge(dut.clk)
    b = await axi_read(dut, REG_VALUE)
    assert a == b, f"timer disabled but counting: {a} -> {b}"

    await axi_write(dut, REG_CTRL, 0x1, wstrb=0x1)     # enable
    c = await axi_read(dut, REG_VALUE)
    for _ in range(10):
        await RisingEdge(dut.clk)
    d = await axi_read(dut, REG_VALUE)
    assert d > c, f"timer not counting after enable: {c} -> {d}"
    ctrl = await axi_read(dut, REG_CTRL)
    assert ctrl & 0x1, f"CTRL.enable readback wrong: {ctrl:#x}"
    dut._log.info("timer enable/disable strobe PASS")


@cocotb.test()
async def test_timer_w_before_aw(dut):
    """WVALID before AWVALID: BVALID only after AW; early W commits CTRL=0."""
    await init_dut(dut)
    ctrl0 = await axi_read(dut, REG_CTRL)
    assert ctrl0 & 0x1, f"reset CTRL.enable should be 1: {ctrl0:#x}"

    # Present W only: CTRL=0x0, byte lane 0
    dut.wvalid.value = 1
    dut.wdata.value = 0x0
    dut.wstrb.value = 0x1
    await ReadOnly()
    assert int(dut.wready.value) == 1, "W beat not accepted early"
    await RisingEdge(dut.clk)
    dut.wvalid.value = 0
    for _ in range(3):
        await ReadOnly()
        assert int(dut.bvalid.value) == 0, "BVALID before AW handshake"
        await RisingEdge(dut.clk)

    ctrl1 = await axi_read(dut, REG_CTRL)
    assert ctrl1 & 0x1, "early W committed before AW"

    # Complete the write with AW
    dut.awvalid.value = 1
    dut.awaddr.value = REG_CTRL
    while True:
        await ReadOnly()
        aw_hs = int(dut.awready.value)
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

    ctrl2 = await axi_read(dut, REG_CTRL)
    assert not (ctrl2 & 0x1), f"W-before-AW CTRL write lost: {ctrl2:#x}"
    v0 = await axi_read(dut, REG_VALUE)
    for _ in range(10):
        await RisingEdge(dut.clk)
    v1 = await axi_read(dut, REG_VALUE)
    assert v0 == v1, f"timer still counting after W-before-AW disable: {v0} -> {v1}"
    dut._log.info("timer W-before-AW PASS")
