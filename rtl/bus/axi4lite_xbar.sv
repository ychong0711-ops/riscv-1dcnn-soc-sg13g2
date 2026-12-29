// -----------------------------------------------------------------------------
// axi4lite_xbar.sv -- 1-Master / 4-Slave AXI4-Lite crossbar (address decoder)
// Project : riscv-1dcnn-soc-sg13g2
//
// Address map (decode on addr[31:28], use addr[29:28] as slave index):
//   0x0xxxxxxx -> s0 : On-chip BRAM   (0x0000_0000, 64 KB)
//   0x1xxxxxxx -> s1 : UART           (0x1000_0000)
//   0x2xxxxxxx -> s2 : Timer          (0x2000_0000)
//   0x3xxxxxxx -> s3 : 1D-CNN Accel   (0x3000_0000)
//   0x4xxxxxxx.. -> local SLVERR responder
//
// Protocol: single-outstanding per direction, in-order, no reordering.
// AW and W are routed to the same slave (selection latched on AW handshake);
// W arriving before AW is held off (WREADY low) until AW is accepted.
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps
`default_nettype none

module axi4lite_xbar (
    input wire clk,
    input wire rst_n,

    // Master port (from CPU)
    input  wire        m_awvalid,
    output wire        m_awready,
    input  wire [31:0] m_awaddr,
    input  wire [ 2:0] m_awprot,
    input  wire        m_wvalid,
    output wire        m_wready,
    input  wire [31:0] m_wdata,
    input  wire [ 3:0] m_wstrb,
    output wire        m_bvalid,
    output wire [ 1:0] m_bresp,
    input  wire        m_bready,
    input  wire        m_arvalid,
    output wire        m_arready,
    input  wire [31:0] m_araddr,
    input  wire [ 2:0] m_arprot,
    output wire        m_rvalid,
    output wire [31:0] m_rdata,
    output wire [ 1:0] m_rresp,
    input  wire        m_rready,

    // Slave ports s0..s3
    output wire        s0_awvalid, input wire s0_awready, output wire [31:0] s0_awaddr, output wire [2:0] s0_awprot,
    output wire        s0_wvalid,  input wire s0_wready,  output wire [31:0] s0_wdata,  output wire [3:0] s0_wstrb,
    input  wire        s0_bvalid,  output wire s0_bready, input  wire [1:0]  s0_bresp,
    output wire        s0_arvalid, input wire s0_arready, output wire [31:0] s0_araddr, output wire [2:0] s0_arprot,
    input  wire        s0_rvalid,  output wire s0_rready, input  wire [31:0] s0_rdata,  input  wire [1:0] s0_rresp,

    output wire        s1_awvalid, input wire s1_awready, output wire [31:0] s1_awaddr, output wire [2:0] s1_awprot,
    output wire        s1_wvalid,  input wire s1_wready,  output wire [31:0] s1_wdata,  output wire [3:0] s1_wstrb,
    input  wire        s1_bvalid,  output wire s1_bready, input  wire [1:0]  s1_bresp,
    output wire        s1_arvalid, input wire s1_arready, output wire [31:0] s1_araddr, output wire [2:0] s1_arprot,
    input  wire        s1_rvalid,  output wire s1_rready, input  wire [31:0] s1_rdata,  input  wire [1:0] s1_rresp,

    output wire        s2_awvalid, input wire s2_awready, output wire [31:0] s2_awaddr, output wire [2:0] s2_awprot,
    output wire        s2_wvalid,  input wire s2_wready,  output wire [31:0] s2_wdata,  output wire [3:0] s2_wstrb,
    input  wire        s2_bvalid,  output wire s2_bready, input  wire [1:0]  s2_bresp,
    output wire        s2_arvalid, input wire s2_arready, output wire [31:0] s2_araddr, output wire [2:0] s2_arprot,
    input  wire        s2_rvalid,  output wire s2_rready, input  wire [31:0] s2_rdata,  input  wire [1:0] s2_rresp,

    output wire        s3_awvalid, input wire s3_awready, output wire [31:0] s3_awaddr, output wire [2:0] s3_awprot,
    output wire        s3_wvalid,  input wire s3_wready,  output wire [31:0] s3_wdata,  output wire [3:0] s3_wstrb,
    input  wire        s3_bvalid,  output wire s3_bready, input  wire [1:0]  s3_bresp,
    output wire        s3_arvalid, input wire s3_arready, output wire [31:0] s3_araddr, output wire [2:0] s3_arprot,
    input  wire        s3_rvalid,  output wire s3_rready, input  wire [31:0] s3_rdata,  input  wire [1:0] s3_rresp
);

    // ------------------------------------------------------------------
    // Decode
    // ------------------------------------------------------------------
    wire [1:0] aw_idx = m_awaddr[29:28];   // valid slave index when mapped
    wire [1:0] ar_idx = m_araddr[29:28];
    wire       aw_err = (m_awaddr[31:28] > 4'h3);
    wire       ar_err = (m_araddr[31:28] > 4'h3);
    wire       ar_go  = m_arvalid & m_arready;

    // ------------------------------------------------------------------
    // Write path (single outstanding; AW and W routed to the same slave)
    // ------------------------------------------------------------------
    reg [1:0] wsel_q;        // slave selected by the accepted AW
    reg       werr_q;        // accepted AW is unmapped
    reg       aw_vld_q;      // AW accepted, W not yet accepted
    reg       w_done_q;      // W accepted for the outstanding write
    reg       werr_bvalid_q; // local B valid for error responses

    wire [3:0] aw_rdy = {s3_awready, s2_awready, s1_awready, s0_awready};
    wire [3:0] w_rdy  = {s3_wready,  s2_wready,  s1_wready,  s0_wready};

    wire wr_busy = aw_vld_q | w_done_q;

    assign m_awready = ~wr_busy & (aw_err ? 1'b1 : aw_rdy[aw_idx]);
    wire aw_go = m_awvalid & m_awready;

    // W routing: use the slave selected by an already-accepted AW, or by
    // the AW handshaking in this cycle. For W-before-AW, hold WREADY low
    // until the AW address is known. A master may legally wait.
    wire       w_has_addr = aw_vld_q | aw_go;
    wire [1:0] w_idx      = aw_vld_q ? wsel_q : aw_idx;
    wire       w_err      = aw_vld_q ? werr_q : aw_err;

    assign m_wready = ~w_done_q & w_has_addr & (w_err ? 1'b1 : w_rdy[w_idx]);
    wire w_go = m_wvalid & m_wready;

    wire [3:0] aw_oh = aw_err ? 4'b0000 : (4'b0001 << aw_idx);
    wire [3:0] w_oh  = (w_has_addr && !w_err) ? (4'b0001 << w_idx) : 4'b0000;

    assign {s3_awvalid, s2_awvalid, s1_awvalid, s0_awvalid} = {4{m_awvalid}} & aw_oh;
    assign {s3_wvalid,  s2_wvalid,  s1_wvalid,  s0_wvalid } =
        {4{m_wvalid & ~w_done_q}} & w_oh;

    assign s0_awaddr = m_awaddr; assign s1_awaddr = m_awaddr;
    assign s2_awaddr = m_awaddr; assign s3_awaddr = m_awaddr;
    assign s0_awprot = m_awprot; assign s1_awprot = m_awprot;
    assign s2_awprot = m_awprot; assign s3_awprot = m_awprot;
    assign s0_wdata  = m_wdata;  assign s1_wdata  = m_wdata;
    assign s2_wdata  = m_wdata;  assign s3_wdata  = m_wdata;
    assign s0_wstrb  = m_wstrb;  assign s1_wstrb  = m_wstrb;
    assign s2_wstrb  = m_wstrb;  assign s3_wstrb  = m_wstrb;

    // B response mux
    wire [3:0] s_bv  = {s3_bvalid, s2_bvalid, s1_bvalid, s0_bvalid};
    wire [3:0] b_oh  = 4'b0001 << wsel_q;

    assign m_bvalid = werr_q ? werr_bvalid_q : |(s_bv & b_oh);
    assign m_bresp  = werr_q ? 2'b10 :
                      s_bv[0] ? s0_bresp :
                      s_bv[1] ? s1_bresp :
                      s_bv[2] ? s2_bresp : s3_bresp;
    assign s0_bready = m_bready & ~werr_q & b_oh[0];
    assign s1_bready = m_bready & ~werr_q & b_oh[1];
    assign s2_bready = m_bready & ~werr_q & b_oh[2];
    assign s3_bready = m_bready & ~werr_q & b_oh[3];

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wsel_q        <= 2'd0;
            werr_q        <= 1'b0;
            aw_vld_q      <= 1'b0;
            w_done_q      <= 1'b0;
            werr_bvalid_q <= 1'b0;
        end else begin
            if (aw_go) begin
                wsel_q <= aw_idx;
                werr_q <= aw_err;
            end

            // Error responder: B one cycle after W commit.
            if (w_go && w_err)
                werr_bvalid_q <= 1'b1;
            if (werr_bvalid_q && m_bready)
                werr_bvalid_q <= 1'b0;

            // Track AW/W progress; the outstanding write ends at B.
            if (w_go) begin
                aw_vld_q <= 1'b0;
                w_done_q <= 1'b1;
            end else if (aw_go) begin
                aw_vld_q <= 1'b1;
                w_done_q <= 1'b0;
            end else if (m_bvalid && m_bready) begin
                w_done_q <= 1'b0;
            end
        end
    end

    // ------------------------------------------------------------------
    // Read path
    // ------------------------------------------------------------------
    reg [1:0] rsel_q;
    reg       rerr_q;
    reg       rerr_bvalid_q;

    wire [3:0] ar_rdy = {s3_arready, s2_arready, s1_arready, s0_arready};
    assign m_arready = ar_err ? 1'b1 : ar_rdy[ar_idx];

    wire [3:0] ar_oh = ar_err ? 4'b0000 : (4'b0001 << ar_idx);
    assign {s3_arvalid, s2_arvalid, s1_arvalid, s0_arvalid} = {4{m_arvalid}} & ar_oh;

    assign s0_araddr = m_araddr; assign s1_araddr = m_araddr;
    assign s2_araddr = m_araddr; assign s3_araddr = m_araddr;
    assign s0_arprot = m_arprot; assign s1_arprot = m_arprot;
    assign s2_arprot = m_arprot; assign s3_arprot = m_arprot;

    wire [3:0] s_rv = {s3_rvalid, s2_rvalid, s1_rvalid, s0_rvalid};
    wire [3:0] r_oh = 4'b0001 << rsel_q;

    assign m_rvalid = rerr_q ? rerr_bvalid_q : |(s_rv & r_oh);
    assign m_rdata  = rerr_q ? 32'hDEAD_BEEF :
                      s_rv[0] ? s0_rdata :
                      s_rv[1] ? s1_rdata :
                      s_rv[2] ? s2_rdata : s3_rdata;
    assign m_rresp  = rerr_q ? 2'b10 :
                      s_rv[0] ? s0_rresp :
                      s_rv[1] ? s1_rresp :
                      s_rv[2] ? s2_rresp : s3_rresp;
    assign s0_rready = m_rready & ~rerr_q & r_oh[0];
    assign s1_rready = m_rready & ~rerr_q & r_oh[1];
    assign s2_rready = m_rready & ~rerr_q & r_oh[2];
    assign s3_rready = m_rready & ~rerr_q & r_oh[3];

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rsel_q        <= 2'd0;
            rerr_q        <= 1'b0;
            rerr_bvalid_q <= 1'b0;
        end else begin
            if (ar_go) begin
                rsel_q <= ar_idx;
                rerr_q <= ar_err;
            end
            if (ar_go && ar_err)
                rerr_bvalid_q <= 1'b1;
            if (rerr_bvalid_q && m_rready)
                rerr_bvalid_q <= 1'b0;
        end
    end

endmodule
`default_nettype wire
