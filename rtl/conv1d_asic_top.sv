// -----------------------------------------------------------------------------
// conv1d_asic_top.sv -- SPI-wrapped conv1d accelerator for ASIC tape-out
// Project : riscv-1dcnn-soc-sg13g2 (Phase 3: IHP SG13G2 RTL-to-GDSII)
//
// Purpose: the bare conv1d_accel has a wide AXI4-Lite port set (dozens of
// pins). For a small ASIC package, it is wrapped behind a 4-wire SPI slave
// (CS_N, SCLK, MOSI, MISO) so the die only needs ~7 signal pins.
//
// SPI protocol (mode 0: CPOL=0, CPHA=0), MSB first, 32-bit frames:
//   frame = [31]     rw        : 1 = read, 0 = write
//           [30:24]  addr[6:0] : register word address (offset >> 2, 0x00..0x07)
//           [23:0]   data      : write data / read data field
//   * WRITE: applied internally when the 32nd bit is captured.
//   * READ : pipelined - the MISO field of frame N carries the data of the
//            address given in frame N-1 (classic SPI device behaviour; the
//            internal read is issued early, as soon as the address bits have
//            been clocked in). Issue a dummy frame after a read command.
//            Read data field is the low 24 bits of the 32-bit register.
//
// Timing constraint: SCLK period >= 4 x CLK period (all logic runs in the
// single system clock domain; SCLK/MOSI/CS_N are sampled synchronously).
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps
`default_nettype none

module conv1d_asic_top (
    input  wire clk,
    input  wire rst_n,

    input  wire spi_cs_n,      // chip select, active low
    input  wire spi_sclk,      // serial clock (mode 0)
    input  wire spi_mosi,      // serial data in
    output wire spi_miso,      // serial data out

    output wire irq_o          // accelerator done interrupt (irq_en & done)
);
    // ------------------------------------------------------------------
    // Synchronous edge detection of SPI inputs (SCLK >= CLK/4 required)
    // ------------------------------------------------------------------
    reg [1:0] sclk_sync_q;
    reg [1:0] cs_sync_q;
    reg       mosi_sync_q;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sclk_sync_q <= 2'b11;
            cs_sync_q   <= 2'b11;
            mosi_sync_q <= 1'b0;
        end else begin
            sclk_sync_q <= {sclk_sync_q[0], spi_sclk};
            cs_sync_q   <= {cs_sync_q[0], spi_cs_n};
            mosi_sync_q <= spi_mosi;
        end
    end

    wire sclk_rise =  sclk_sync_q[0] & ~sclk_sync_q[1];   // newest=1, older=0
    wire sclk_fall = ~sclk_sync_q[0] &  sclk_sync_q[1];   // newest=0, older=1
    wire cs_active = ~cs_sync_q[1];
    wire cs_fall   =  cs_sync_q[0] & ~cs_sync_q[1];

    // ------------------------------------------------------------------
    // SPI shift registers / bit counter
    // ------------------------------------------------------------------
    reg [31:0] rx_shift_q;
    reg [4:0]  bitcnt_q;
    reg [31:0] tx_shift_q;
    reg [31:0] rd_data_q;            // last completed internal read
    reg        rd_early_q;           // read already issued for this frame
    reg        frame_commit_q;       // 1-cycle pulse: 32 bits complete

    wire [31:0] frame  = rx_shift_q; // valid when frame_commit_q
    wire        f_rw   = frame[31];
    wire [6:0]  f_addr = frame[30:24];
    wire [23:0] f_data = frame[23:0];

    // ------------------------------------------------------------------
    // Internal single-outstanding AXI4-Lite master
    // ------------------------------------------------------------------
    localparam M_IDLE = 3'd0, M_WRITE = 3'd1, M_WWAIT = 3'd2,
               M_READ  = 3'd3, M_RWAIT = 3'd4;
    reg [2:0]  m_state_q;
    reg        req_wr_q, req_rd_q;
    reg [6:0]  req_addr_q;
    reg [23:0] req_data_q;

    wire m_can_queue = !req_wr_q && !req_rd_q && (m_state_q == M_IDLE);

    wire       m_awvalid, m_wvalid, m_bready, m_arvalid, m_rready;
    wire       m_awready, m_wready, m_arready, m_bvalid, m_rvalid;
    wire [31:0] m_awaddr, m_wdata, m_araddr, m_rdata;
    wire [3:0]  m_wstrb;
    wire [1:0]  m_bresp, m_rresp;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            m_state_q  <= M_IDLE;
            req_wr_q   <= 1'b0;
            req_rd_q   <= 1'b0;
            req_addr_q <= 7'd0;
            req_data_q <= 24'd0;
            rd_early_q <= 1'b0;
        end else begin
            // queue requests: write at frame commit; read as early as the
            // address bits are in (bit counter reached 8)
            if (frame_commit_q && f_rw == 1'b0 && m_can_queue) begin
                req_wr_q   <= 1'b1;
                req_addr_q <= f_addr;
                req_data_q <= f_data;
            end
            if (sclk_rise && cs_active && bitcnt_q == 5'd8 &&
                rx_shift_q[7] == 1'b1 && !rd_early_q && m_can_queue) begin
                // 8 bits clocked in: after left-shifting, the header
                // {rw, addr[6:0]} sits at rx_shift_q[7:0]
                req_rd_q   <= 1'b1;                  // early read issue
                req_addr_q <= rx_shift_q[6:0];
                rd_early_q <= 1'b1;
            end
            if (frame_commit_q && f_rw == 1'b1 && !rd_early_q && m_can_queue) begin
                req_rd_q   <= 1'b1;                  // fallback read issue
                req_addr_q <= f_addr;
            end
            if (frame_commit_q)
                rd_early_q <= 1'b0;

            case (m_state_q)
                M_IDLE: begin
                    if (req_wr_q)
                        m_state_q <= M_WRITE;
                    else if (req_rd_q)
                        m_state_q <= M_READ;
                end
                M_WRITE: if (m_awready && m_wready)
                    m_state_q <= M_WWAIT;
                M_WWAIT: if (m_bvalid) begin
                    m_state_q <= M_IDLE;
                    req_wr_q  <= 1'b0;
                end
                M_READ: if (m_arready)
                    m_state_q <= M_RWAIT;
                M_RWAIT: if (m_rvalid) begin
                    m_state_q <= M_IDLE;
                    req_rd_q  <= 1'b0;
                end
                default: m_state_q <= M_IDLE;
            endcase
        end
    end

    assign m_awvalid = (m_state_q == M_WRITE);
    assign m_wvalid  = (m_state_q == M_WRITE);
    assign m_awaddr  = {23'd0, req_addr_q, 2'b00};
    assign m_wdata   = {8'd0, req_data_q};
    assign m_wstrb   = 4'b1111;
    assign m_bready  = 1'b1;
    assign m_arvalid = (m_state_q == M_READ);
    assign m_araddr  = {23'd0, req_addr_q, 2'b00};
    assign m_rready  = 1'b1;

    // capture read result when it returns
    always @(posedge clk) begin
        if (m_state_q == M_RWAIT && m_rvalid)
            rd_data_q <= m_rdata;
    end

    // ------------------------------------------------------------------
    // SPI frame capture / miso shift-out
    // ------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rx_shift_q     <= 32'd0;
            bitcnt_q       <= 5'd0;
            tx_shift_q     <= 32'd0;
            frame_commit_q <= 1'b0;
        end else begin
            frame_commit_q <= 1'b0;
            if (cs_fall) begin
                rx_shift_q <= 32'd0;
                bitcnt_q   <= 5'd0;
                tx_shift_q <= {1'b0, rd_data_q[23:0], 7'd0}; // pipelined miso
            end else if (cs_active) begin
                if (sclk_rise) begin
                    rx_shift_q <= {rx_shift_q[30:0], mosi_sync_q};
                    bitcnt_q   <= bitcnt_q + 5'd1;      // wraps 32 -> 0
                    if (bitcnt_q == 5'd31)
                        frame_commit_q <= 1'b1;         // decode next cycle
                end
                if (frame_commit_q)
                    tx_shift_q <= {1'b0, rd_data_q[23:0], 7'd0}; // next miso
                if (sclk_fall)
                    tx_shift_q <= {tx_shift_q[30:0], 1'b0};
            end
        end
    end

    assign spi_miso = tx_shift_q[31];

    // ------------------------------------------------------------------
    // Accelerator core (identical to SoC instance)
    // ------------------------------------------------------------------
    conv1d_accel u_core (
        .clk(clk), .rst_n(rst_n),
        .awvalid(m_awvalid), .awready(m_awready), .awaddr(m_awaddr), .awprot(3'b0),
        .wvalid (m_wvalid),  .wready (m_wready),  .wdata (m_wdata),  .wstrb (m_wstrb),
        .bvalid (m_bvalid),  .bresp (m_bresp),    .bready(m_bready),
        .arvalid(m_arvalid), .arready(m_arready), .araddr(m_araddr), .arprot(3'b0),
        .rvalid (m_rvalid),  .rdata  (m_rdata),    .rresp (m_rresp),
        .rready (1'b1),
        .irq(irq_o)
    );

endmodule
`default_nettype wire
