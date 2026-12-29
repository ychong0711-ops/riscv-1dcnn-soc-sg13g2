# -----------------------------------------------------------------------------
# test_uart.py -- cocotb test for the UART AXI4-Lite slave (TX path focus)
# Project : riscv-1dcnn-soc-sg13g2
#
# Drives the AXI4-Lite slave port, pushes bytes into the TX FIFO and decodes
# the serial TX line (8N1) to verify the transmitted bytes bit-exactly.
# -----------------------------------------------------------------------------
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import RisingEdge, ReadOnly, Timer

REG_DATA, REG_STATUS, REG_CLKDIV = 0x00, 0x04, 0x08


async def axi_write(dut, addr, data):
    dut.awvalid.value = 1
    dut.awaddr.value = addr
    dut.wvalid.value = 1
    dut.wdata.value = data
    dut.wstrb.value = 0xF
    while True:
        await ReadOnly()
        aw_hs = int(dut.awvalid.value) and int(dut.awready.value)
        w_hs = int(dut.wvalid.value) and int(dut.wready.value)
        await RisingEdge(dut.clk)
        if aw_hs and w_hs:
            break
    dut.awvalid.value = 0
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
async def test_uart_tx(dut):
    """Push 'OK\\n' through the TX FIFO and decode the serial line."""
    cocotb.start_soon(Clock(dut.clk, 10, units="ns").start())
    dut.rst_n.value = 0
    for f in ("awvalid", "wvalid", "arvalid", "bready", "rready"):
        getattr(dut, f).value = 0
    for _ in range(4):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)

    msg = [ord('O'), ord('K'), ord('\n')]
    for c in msg:
        st = await axi_read(dut, REG_STATUS)
        assert not (st & 0x1), f"rx_avail unexpected: {st:#x}"
        await axi_write(dut, REG_DATA, c)

    # decode the serial line (8N1) until 3 bytes or timeout
    div = 434
    try:
        div = int(dut.UART_CLK_DIV.value)
    except AttributeError:
        pass

    out = []
    bit_idx = -1
    cyc_in_bit = 0
    byte = 0
    prev = 1
    for _ in range(n_timeout := div * 12 * len(msg) + 8 * div):
        await RisingEdge(dut.clk)
        txd = int(dut.txd.value)
        if bit_idx < 0:
            if prev == 1 and txd == 0:
                bit_idx = 0
                cyc_in_bit = 0
                byte = 0
        else:
            cyc_in_bit += 1
            if cyc_in_bit == div * (bit_idx + 1) + div // 2:
                byte |= txd << bit_idx
                bit_idx += 1
                if bit_idx == 8:
                    out.append(byte)
                    bit_idx = -1
                    if len(out) == len(msg):
                        break
        prev = txd

    assert out == msg, f"uart decoded {out} != {msg}"
    st = await axi_read(dut, REG_STATUS)
    assert st & 0x2, "tx_busy should be 0 after all bytes sent"
    dut._log.info(f"UART TX PASS: decoded {bytes(out)!r}")


async def uart_send_frame(dut, byte, div):
    """Drive one 8N1 frame (start, d0..d7 LSB-first, stop) on rxd."""
    dut.rxd.value = 0
    for _ in range(div):
        await RisingEdge(dut.clk)
    for i in range(8):
        dut.rxd.value = (byte >> i) & 1
        for _ in range(div):
            await RisingEdge(dut.clk)
    dut.rxd.value = 1
    for _ in range(div):
        await RisingEdge(dut.clk)


async def init_rx_dut(dut, div):
    cocotb.start_soon(Clock(dut.clk, 10, units="ns").start())
    dut.rst_n.value = 0
    for f in ("awvalid", "wvalid", "arvalid", "bready", "rready"):
        getattr(dut, f).value = 0
    dut.awaddr.value = 0
    dut.wdata.value = 0
    dut.wstrb.value = 0
    dut.araddr.value = 0
    dut.rxd.value = 1
    for _ in range(4):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)
    await axi_write(dut, REG_CLKDIV, div)
    assert await axi_read(dut, REG_CLKDIV) == div
    for _ in range(div * 2):                   # idle line high
        await RisingEdge(dut.clk)


@cocotb.test()
async def test_uart_rx_single(dut):
    """Inject 8N1 frames on rxd and read them back via STATUS/DATA."""
    div = 16
    await init_rx_dut(dut, div)

    for b in (0x41, 0x00, 0xFF, 0x55, 0xA3):
        await uart_send_frame(dut, b, div)
        for _ in range(div):                   # let stop-bit sampling finish
            await RisingEdge(dut.clk)
        st = await axi_read(dut, REG_STATUS)
        assert st & 0x1, f"rx_avail not set after {b:#04x}: STATUS={st:#x}"
        rd = await axi_read(dut, REG_DATA)
        assert (rd & 0xFF) == b, \
            f"UART RX mismatch: got {rd & 0xFF:#04x}, want {b:#04x}"
        st = await axi_read(dut, REG_STATUS)
        assert not (st & 0x1), f"RX FIFO not empty after pop: STATUS={st:#x}"
    dut._log.info("UART RX PASS: single-byte frames")


@cocotb.test()
async def test_uart_rx_fifo_and_overflow(dut):
    """Back-to-back frames fill the 16-entry RX FIFO; overflow frames drop."""
    div = 16
    await init_rx_dut(dut, div)

    msg = [0x10 + i for i in range(20)]
    for b in msg:
        await uart_send_frame(dut, b, div)
    for _ in range(div * 2):
        await RisingEdge(dut.clk)

    got = []
    for _ in range(16):
        st = await axi_read(dut, REG_STATUS)
        assert st & 0x1, f"rx_avail dropped after {len(got)} bytes: {st:#x}"
        rd = await axi_read(dut, REG_DATA)
        got.append(rd & 0xFF)
    assert got == msg[:16], f"RX FIFO contents wrong: {got} != {msg[:16]}"
    st = await axi_read(dut, REG_STATUS)
    assert not (st & 0x1), f"rx_avail still set after 16 pops: {st:#x}"
    dut._log.info("UART RX FIFO + overflow PASS")


@cocotb.test()
async def test_uart_w_before_aw(dut):
    """WVALID before AWVALID: no BVALID before AW; write still commits."""
    cocotb.start_soon(Clock(dut.clk, 10, units="ns").start())
    dut.rst_n.value = 0
    for f in ("awvalid", "wvalid", "arvalid", "bready", "rready"):
        getattr(dut, f).value = 0
    dut.awaddr.value = 0
    dut.wdata.value = 0
    dut.wstrb.value = 0
    dut.araddr.value = 0
    dut.rxd.value = 1
    for _ in range(4):
        await RisingEdge(dut.clk)
    dut.rst_n.value = 1
    await RisingEdge(dut.clk)

    # Present W only (writing CLKDIV = 0x1234)
    dut.wvalid.value = 1
    dut.wdata.value = 0x1234
    dut.wstrb.value = 0xF
    await ReadOnly()
    assert int(dut.wready.value) == 1, "W beat not accepted early"
    await RisingEdge(dut.clk)
    dut.wvalid.value = 0
    for _ in range(3):
        await ReadOnly()
        assert int(dut.bvalid.value) == 0, "BVALID before AW handshake"
        await RisingEdge(dut.clk)
    c0 = await axi_read(dut, REG_CLKDIV)
    assert c0 != 0x1234, "early W committed before AW"

    # Complete the write with AW
    dut.awvalid.value = 1
    dut.awaddr.value = REG_CLKDIV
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
    c1 = await axi_read(dut, REG_CLKDIV)
    assert c1 == 0x1234, f"W-before-AW CLKDIV write lost: {c1:#x}"
    dut._log.info("UART W-before-AW PASS")
