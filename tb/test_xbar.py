# -----------------------------------------------------------------------------
# test_xbar.py -- cocotb tests for the AXI4-Lite crossbar
# Project : riscv-1dcnn-soc-sg13g2
#
# Checks:
#   - W beat after an AW handshake still routes to the AW-selected slave even
#     if the master changes AWADDR after the handshake
#   - W-before-AW: WREADY stays low (and no slave sees WVALID) until AW is
#     accepted; then AW and W route to the same slave
#   - unmapped address write returns SLVERR and clears BVALID on handshake
# -----------------------------------------------------------------------------
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly

SLAVES = range(4)


def wval(dut, i):
    return int(getattr(dut, f"s{i}_wvalid").value)


def awval(dut, i):
    return int(getattr(dut, f"s{i}_awvalid").value)


async def init_xbar(dut):
    cocotb.start_soon(Clock(dut.clk, 10, units="ns").start())
    for s in ("m_awvalid", "m_wvalid", "m_arvalid", "m_bready", "m_rready"):
        getattr(dut, s).value = 0
    dut.m_awaddr.value = 0
    dut.m_wdata.value = 0
    dut.m_wstrb.value = 0
    dut.m_araddr.value = 0
    dut.m_awprot.value = 0
    dut.m_arprot.value = 0
    for i in SLAVES:
        getattr(dut, f"s{i}_awready").value = 1
        getattr(dut, f"s{i}_wready").value = 1
        getattr(dut, f"s{i}_bvalid").value = 0
        getattr(dut, f"s{i}_bresp").value = 0
        getattr(dut, f"s{i}_arready").value = 1
        getattr(dut, f"s{i}_rvalid").value = 0
        getattr(dut, f"s{i}_rdata").value = 0
        getattr(dut, f"s{i}_rresp").value = 0
    dut.rst_n.value = 0
    for _ in range(3):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)


@cocotb.test()
async def test_w_routes_to_accepted_aw_address(dut):
    """AWADDR change after AW handshake must not redirect the W beat."""
    await init_xbar(dut)

    # AW to slave 0 (BRAM)
    dut.m_awvalid.value = 1
    dut.m_awaddr.value = 0x0000_0010
    await ReadOnly()
    assert int(dut.m_awready.value) == 1
    assert awval(dut, 0) == 1 and awval(dut, 1) == 0
    await RisingEdge(dut.clk)
    dut.m_awvalid.value = 0

    # AWADDR may change after the AW handshake; W must go to slave 0
    dut.m_awaddr.value = 0x1000_0010
    dut.m_wvalid.value = 1
    dut.m_wdata.value = 0xCAFEBABE
    dut.m_wstrb.value = 0xF
    await ReadOnly()
    assert int(dut.m_wready.value) == 1
    w = [wval(dut, i) for i in SLAVES]
    assert w == [1, 0, 0, 0], f"W misrouted: s_wvalid={w}, expected [1,0,0,0]"
    await RisingEdge(dut.clk)
    dut.m_wvalid.value = 0

    # Slave 0 B response reaches the master
    dut.s0_bvalid.value = 1
    dut.s0_bresp.value = 0
    dut.m_bready.value = 1
    await ReadOnly()
    assert int(dut.m_bvalid.value) == 1
    assert int(dut.s0_bready.value) == 1
    assert int(dut.s1_bready.value) == 0
    await RisingEdge(dut.clk)
    dut.s0_bvalid.value = 0
    dut.m_bready.value = 0
    dut._log.info("xbar AW-address latch PASS")


@cocotb.test()
async def test_w_before_aw(dut):
    """WVALID before AWVALID: WREADY held low until AW, then routed by AW."""
    await init_xbar(dut)

    dut.m_wvalid.value = 1
    dut.m_wdata.value = 0x12345678
    dut.m_wstrb.value = 0xF
    dut.m_awvalid.value = 0
    for _ in range(2):
        await ReadOnly()
        assert int(dut.m_wready.value) == 0, "WREADY high before AW address known"
        assert [wval(dut, i) for i in SLAVES] == [0, 0, 0, 0], \
            "W routed without AW"
        await RisingEdge(dut.clk)

    # Present AW for slave 2 (Timer) while W is still held
    dut.m_awvalid.value = 1
    dut.m_awaddr.value = 0x2000_0040
    await ReadOnly()
    assert int(dut.m_awready.value) == 1
    assert awval(dut, 2) == 1
    assert wval(dut, 2) == 1
    assert int(dut.m_wready.value) == 1
    await RisingEdge(dut.clk)
    dut.m_awvalid.value = 0
    dut.m_wvalid.value = 0

    dut.s2_bvalid.value = 1
    dut.s2_bresp.value = 0
    dut.m_bready.value = 1
    await ReadOnly()
    assert int(dut.m_bvalid.value) == 1
    assert int(dut.s2_bready.value) == 1
    assert int(dut.s0_bready.value) == 0
    await RisingEdge(dut.clk)
    dut.s2_bvalid.value = 0
    dut.m_bready.value = 0
    dut._log.info("xbar W-before-AW PASS")


@cocotb.test()
async def test_unmapped_error_response(dut):
    """Unmapped write (with W before AW) returns SLVERR and clears BVALID."""
    await init_xbar(dut)

    dut.m_wvalid.value = 1
    dut.m_wdata.value = 0xDEAD
    dut.m_wstrb.value = 0xF
    await ReadOnly()
    assert int(dut.m_wready.value) == 0
    await RisingEdge(dut.clk)

    dut.m_awvalid.value = 1
    dut.m_awaddr.value = 0x4000_0000
    await ReadOnly()
    assert int(dut.m_awready.value) == 1
    assert int(dut.m_wready.value) == 1
    assert [wval(dut, i) for i in SLAVES] == [0, 0, 0, 0]
    await RisingEdge(dut.clk)
    dut.m_awvalid.value = 0
    dut.m_wvalid.value = 0

    dut.m_bready.value = 1
    await ReadOnly()
    assert int(dut.m_bvalid.value) == 1
    assert int(dut.m_bresp.value) == 2, "unmapped write must return SLVERR"
    await RisingEdge(dut.clk)
    dut.m_bready.value = 0
    await ReadOnly()
    assert int(dut.m_bvalid.value) == 0, "error BVALID not cleared after handshake"
    dut._log.info("xbar unmapped SLVERR PASS")
