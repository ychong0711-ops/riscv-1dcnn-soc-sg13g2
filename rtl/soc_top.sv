// -----------------------------------------------------------------------------
// soc_top.sv -- PicoRV32 (RV32IMC) SoC with AXI4-Lite bus fabric
// Project : riscv-1dcnn-soc-sg13g2
//
//   PicoRV32 (picorv32_axi)  ->  axi4lite_xbar (1M/4S)
//                                 ├─ s0: axi4lite_bram  0x0000_0000 (64 KB,
//                                 |      firmware image "firmware.hex")
//                                 ├─ s1: uart           0x1000_0000
//                                 ├─ s2: timer          0x2000_0000
//                                 └─ s3: conv1d_accel   0x3000_0000
//
// IRQ: the accelerator's done interrupt is exported as accel_irq (level,
// irq_en & done). The bare-metal firmware benchmarks in this repository poll
// STATUS.done; CYCLE_CNT is measured in hardware so polling does not skew
// the measurement. (picorv32_axi wrapper does not expose the CPU IRQ port.)
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps
`default_nettype none

module soc_top #(
    parameter UART_CLK_DIV = 434,        // 50 MHz / 115200
    parameter STACKADDR    = 32'h0000_fff0,
    parameter CPU_TRACE    = 1'b0,
    parameter PROGADDR_RESET = 32'h0000_0000
) (
    input  wire clk,
    input  wire resetn,                  // active-low

    input  wire uart_rxd,
    output wire uart_txd,

    output wire accel_irq,               // conv1d_accel done interrupt
    output wire led_trap                 // CPU trap indicator
);
    // ------------------------------------------------------------------
    // CPU (PicoRV32 with AXI4-Lite adapter)
    // ------------------------------------------------------------------
    wire        cpu_awvalid, cpu_awready;
    wire [31:0] cpu_awaddr;
    wire [ 2:0] cpu_awprot;
    wire        cpu_wvalid, cpu_wready;
    wire [31:0] cpu_wdata;
    wire [ 3:0] cpu_wstrb;
    wire        cpu_bvalid, cpu_bready;
    wire [ 1:0] cpu_bresp;
    wire        cpu_arvalid, cpu_arready;
    wire [31:0] cpu_araddr;
    wire [ 2:0] cpu_arprot;
    wire        cpu_rvalid, cpu_rready;
    wire [31:0] cpu_rdata;
    wire [ 1:0] cpu_rresp;

    picorv32_axi #(
        .PROGADDR_RESET  (PROGADDR_RESET),
        .STACKADDR       (STACKADDR),
        .ENABLE_MUL      (1'b1),
        .ENABLE_FAST_MUL (1'b1),
        .ENABLE_DIV      (1'b1),
        .COMPRESSED_ISA  (1'b1),
        .BARREL_SHIFTER  (1'b1),
        .ENABLE_TRACE    (CPU_TRACE)
    ) u_cpu (
        .clk   (clk),
        .resetn(resetn),
        .trap  (led_trap),

        .mem_axi_awvalid (cpu_awvalid),
        .mem_axi_awready (cpu_awready),
        .mem_axi_awaddr  (cpu_awaddr),
        .mem_axi_awprot  (cpu_awprot),
        .mem_axi_wvalid  (cpu_wvalid),
        .mem_axi_wready  (cpu_wready),
        .mem_axi_wdata   (cpu_wdata),
        .mem_axi_wstrb   (cpu_wstrb),
        .mem_axi_bvalid  (cpu_bvalid),
        .mem_axi_bready  (cpu_bready),
        .mem_axi_arvalid (cpu_arvalid),
        .mem_axi_arready (cpu_arready),
        .mem_axi_araddr  (cpu_araddr),
        .mem_axi_arprot  (cpu_arprot),
        .mem_axi_rvalid  (cpu_rvalid),
        .mem_axi_rready  (cpu_rready),
        .mem_axi_rdata   (cpu_rdata),

        .pcpi_valid (), .pcpi_insn (), .pcpi_rs1 (), .pcpi_rs2 (),
        .pcpi_wr (1'b0), .pcpi_rd (32'b0), .pcpi_wait (1'b0), .pcpi_ready (1'b0),
        .irq (32'b0), .eoi (),
        .trace_valid (), .trace_data ()
    );

    // ------------------------------------------------------------------
    // Bus fabric
    // ------------------------------------------------------------------
    wire [3:0] s_awvalid, s_awready, s_wvalid, s_wready, s_bvalid, s_bready;
    wire [3:0] s_arvalid, s_arready, s_rvalid, s_rready;
    wire [31:0] s_awaddr [0:3];
    wire [31:0] s_wdata  [0:3];
    wire [31:0] s_araddr [0:3];
    wire [3:0]  s_wstrb  [0:3];
    wire [1:0]  s_bresp  [0:3];
    wire [31:0] s_rdata  [0:3];
    wire [1:0]  s_rresp  [0:3];

    axi4lite_xbar u_xbar (
        .clk(clk), .rst_n(resetn),

        .m_awvalid(cpu_awvalid), .m_awready(cpu_awready), .m_awaddr(cpu_awaddr), .m_awprot(cpu_awprot),
        .m_wvalid (cpu_wvalid),  .m_wready (cpu_wready),  .m_wdata (cpu_wdata),  .m_wstrb (cpu_wstrb),
        .m_bvalid (cpu_bvalid),  .m_bresp  (cpu_bresp),   .m_bready (cpu_bready),
        .m_arvalid(cpu_arvalid), .m_arready(cpu_arready), .m_araddr(cpu_araddr), .m_arprot(cpu_arprot),
        .m_rvalid (cpu_rvalid),  .m_rdata  (cpu_rdata),   .m_rresp  (cpu_rresp),  .m_rready (cpu_rready),

        .s0_awvalid(s_awvalid[0]), .s0_awready(s_awready[0]), .s0_awaddr(s_awaddr[0]), .s0_awprot(),
        .s0_wvalid (s_wvalid[0]),  .s0_wready (s_wready[0]),  .s0_wdata (s_wdata[0]),  .s0_wstrb (s_wstrb[0]),
        .s0_bvalid (s_bvalid[0]),  .s0_bready (s_bready[0]),  .s0_bresp (s_bresp[0]),
        .s0_arvalid(s_arvalid[0]), .s0_arready(s_arready[0]), .s0_araddr(s_araddr[0]), .s0_arprot(),
        .s0_rvalid (s_rvalid[0]),  .s0_rready (s_rready[0]),  .s0_rdata (s_rdata[0]),  .s0_rresp (s_rresp[0]),

        .s1_awvalid(s_awvalid[1]), .s1_awready(s_awready[1]), .s1_awaddr(s_awaddr[1]), .s1_awprot(),
        .s1_wvalid (s_wvalid[1]),  .s1_wready (s_wready[1]),  .s1_wdata (s_wdata[1]),  .s1_wstrb (s_wstrb[1]),
        .s1_bvalid (s_bvalid[1]),  .s1_bready (s_bready[1]),  .s1_bresp (s_bresp[1]),
        .s1_arvalid(s_arvalid[1]), .s1_arready(s_arready[1]), .s1_araddr(s_araddr[1]), .s1_arprot(),
        .s1_rvalid (s_rvalid[1]),  .s1_rready (s_rready[1]),  .s1_rdata (s_rdata[1]),  .s1_rresp (s_rresp[1]),

        .s2_awvalid(s_awvalid[2]), .s2_awready(s_awready[2]), .s2_awaddr(s_awaddr[2]), .s2_awprot(),
        .s2_wvalid (s_wvalid[2]),  .s2_wready (s_wready[2]),  .s2_wdata (s_wdata[2]),  .s2_wstrb (s_wstrb[2]),
        .s2_bvalid (s_bvalid[2]),  .s2_bready (s_bready[2]),  .s2_bresp (s_bresp[2]),
        .s2_arvalid(s_arvalid[2]), .s2_arready(s_arready[2]), .s2_araddr(s_araddr[2]), .s2_arprot(),
        .s2_rvalid (s_rvalid[2]),  .s2_rready (s_rready[2]),  .s2_rdata (s_rdata[2]),  .s2_rresp (s_rresp[2]),

        .s3_awvalid(s_awvalid[3]), .s3_awready(s_awready[3]), .s3_awaddr(s_awaddr[3]), .s3_awprot(),
        .s3_wvalid (s_wvalid[3]),  .s3_wready (s_wready[3]),  .s3_wdata (s_wdata[3]),  .s3_wstrb (s_wstrb[3]),
        .s3_bvalid (s_bvalid[3]),  .s3_bready (s_bready[3]),  .s3_bresp (s_bresp[3]),
        .s3_arvalid(s_arvalid[3]), .s3_arready(s_arready[3]), .s3_araddr(s_araddr[3]), .s3_arprot(),
        .s3_rvalid (s_rvalid[3]),  .s3_rready (s_rready[3]),  .s3_rdata (s_rdata[3]),  .s3_rresp (s_rresp[3])
    );

    // ------------------------------------------------------------------
    // Slaves
    // ------------------------------------------------------------------
    axi4lite_bram #(
        .ADDR_W   (14),
        .INIT_HEX ("firmware.hex")
    ) u_bram (
        .clk(clk), .rst_n(resetn),
        .awvalid(s_awvalid[0]), .awready(s_awready[0]), .awaddr(s_awaddr[0]), .awprot(3'b0),
        .wvalid (s_wvalid[0]),  .wready (s_wready[0]),  .wdata (s_wdata[0]),  .wstrb (s_wstrb[0]),
        .bvalid (s_bvalid[0]),  .bresp  (s_bresp[0]),   .bready(s_bready[0]),
        .arvalid(s_arvalid[0]), .arready(s_arready[0]), .araddr(s_araddr[0]), .arprot(3'b0),
        .rvalid (s_rvalid[0]),  .rdata  (s_rdata[0]),   .rresp (s_rresp[0]),  .rready(s_rready[0])
    );

    wire _uart_unused;
    uart #(
        .FIFO_DEPTH  (16),
        .UART_CLK_DIV(UART_CLK_DIV)
    ) u_uart (
        .clk(clk), .rst_n(resetn),
        .awvalid(s_awvalid[1]), .awready(s_awready[1]), .awaddr(s_awaddr[1]), .awprot(3'b0),
        .wvalid (s_wvalid[1]),  .wready (s_wready[1]),  .wdata (s_wdata[1]),  .wstrb (s_wstrb[1]),
        .bvalid (s_bvalid[1]),  .bresp  (s_bresp[1]),   .bready(s_bready[1]),
        .arvalid(s_arvalid[1]), .arready(s_arready[1]), .araddr(s_araddr[1]), .arprot(3'b0),
        .rvalid (s_rvalid[1]),  .rdata  (s_rdata[1]),   .rresp (s_rresp[1]),  .rready(s_rready[1]),
        .rxd(uart_rxd), .txd(uart_txd)
    );
    assign _uart_unused = 1'b0;

    timer u_timer (
        .clk(clk), .rst_n(resetn),
        .awvalid(s_awvalid[2]), .awready(s_awready[2]), .awaddr(s_awaddr[2]), .awprot(3'b0),
        .wvalid (s_wvalid[2]),  .wready (s_wready[2]),  .wdata (s_wdata[2]),  .wstrb (s_wstrb[2]),
        .bvalid (s_bvalid[2]),  .bresp  (s_bresp[2]),   .bready(s_bready[2]),
        .arvalid(s_arvalid[2]), .arready(s_arready[2]), .araddr(s_araddr[2]), .arprot(3'b0),
        .rvalid (s_rvalid[2]),  .rdata  (s_rdata[2]),   .rresp (s_rresp[2]),  .rready(s_rready[2])
    );

    conv1d_accel u_accel (
        .clk(clk), .rst_n(resetn),
        .awvalid(s_awvalid[3]), .awready(s_awready[3]), .awaddr(s_awaddr[3]), .awprot(3'b0),
        .wvalid (s_wvalid[3]),  .wready (s_wready[3]),  .wdata (s_wdata[3]),  .wstrb (s_wstrb[3]),
        .bvalid (s_bvalid[3]),  .bresp  (s_bresp[3]),   .bready(s_bready[3]),
        .arvalid(s_arvalid[3]), .arready(s_arready[3]), .araddr(s_araddr[3]), .arprot(3'b0),
        .rvalid (s_rvalid[3]),  .rdata  (s_rdata[3]),   .rresp (s_rresp[3]),  .rready(s_rready[3]),
        .irq(accel_irq)
    );

endmodule
`default_nettype wire
