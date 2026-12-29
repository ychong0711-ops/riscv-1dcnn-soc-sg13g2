// -----------------------------------------------------------------------------
// timer.sv -- 32-bit free-running counter, AXI4-Lite slave interface
// Project : riscv-1dcnn-soc-sg13g2
//
// Register map:
//   0x00 CTRL  R/W : [0] enable (reset = 1)   [1] clear (write 1 = pulse)
//   0x04 VALUE R   : current 32-bit counter snapshot (wraps)
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps
`default_nettype none

module timer (
    input  wire        clk,
    input  wire        rst_n,

    input  wire        awvalid,
    output wire        awready,
    input  wire [31:0] awaddr,
    input  wire [ 2:0] awprot,
    input  wire        wvalid,
    output wire        wready,
    input  wire [31:0] wdata,
    input  wire [ 3:0] wstrb,
    output wire        bvalid,
    output wire [ 1:0] bresp,
    input  wire        bready,

    input  wire        arvalid,
    output wire        arready,
    input  wire [31:0] araddr,
    input  wire [ 2:0] arprot,
    output wire        rvalid,
    output wire [31:0] rdata,
    output wire [ 1:0] rresp,
    input  wire        rready
);
    localparam REG_CTRL  = 8'h00;
    localparam REG_VALUE = 8'h01;

    reg        wr_pend_q;
    reg        w_early_q;
    reg [7:0]  wr_addr_q;
    reg [31:0] wr_data_q;
    reg [3:0]  wr_strb_q;
    reg        wr_commit_q;

    assign awready = ~wr_pend_q;
    assign wready  = 1'b1;

    wire aw_now = awvalid & awready;
    wire w_now  = wvalid;

    wire commit_now = (w_now && (wr_pend_q || aw_now)) ||
                      (aw_now && w_early_q && !w_now);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wr_pend_q   <= 1'b0;
            w_early_q   <= 1'b0;
            wr_commit_q <= 1'b0;
            wr_addr_q   <= 8'd0;
            wr_data_q   <= 32'd0;
            wr_strb_q   <= 4'd0;
        end else begin
            wr_commit_q <= 1'b0;
            if (aw_now)
                wr_addr_q <= {2'd0, awaddr[7:2]};
            if (w_now && !(wr_pend_q || aw_now)) begin
                wr_data_q <= wdata;
                wr_strb_q <= wstrb;
                w_early_q <= 1'b1;
            end
            if (commit_now) begin
                wr_commit_q <= 1'b1;
                if (w_now) begin
                    wr_data_q <= wdata;
                    wr_strb_q <= wstrb;
                end
                wr_pend_q <= 1'b0;
                w_early_q <= 1'b0;
            end else if (aw_now)
                wr_pend_q <= 1'b1;
        end
    end

    reg bvalid_q;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            bvalid_q <= 1'b0;
        else if (commit_now)                     // B only after AW and W both done
            bvalid_q <= 1'b1;
        else if (bvalid_q && bready)
            bvalid_q <= 1'b0;
    end
    assign bvalid = bvalid_q;
    assign bresp  = 2'b00;

    reg        t_en_q;
    reg [31:0] t_cnt_q;
    wire       t_clr = wr_commit_q && (wr_addr_q == REG_CTRL) &&
                       wr_strb_q[0] && wr_data_q[1];

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            t_en_q  <= 1'b1;
            t_cnt_q <= 32'd0;
        end else begin
            if (wr_commit_q && (wr_addr_q == REG_CTRL) && wr_strb_q[0])
                t_en_q <= wr_data_q[0];
            if (t_clr)
                t_cnt_q <= 32'd0;
            else if (t_en_q)
                t_cnt_q <= t_cnt_q + 32'd1;
        end
    end

    // AXI read channel
    reg        rd_pend_q;
    reg [31:0] rd_data_q;
    reg        rvalid_q;
    wire       ar_now = arvalid & arready;

    function [31:0] timer_read_data;
        input [7:0] a;
        begin
            case (a)
                REG_CTRL:  timer_read_data = {30'd0, 1'b0, t_en_q};
                REG_VALUE: timer_read_data = t_cnt_q;
                default:   timer_read_data = 32'h0000_0000;
            endcase
        end
    endfunction

    assign arready = ~rd_pend_q;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rd_pend_q <= 1'b0;
            rvalid_q  <= 1'b0;
            rd_data_q <= 32'd0;
        end else begin
            if (ar_now) begin
                rd_pend_q <= 1'b1;
                rd_data_q <= timer_read_data({2'd0, araddr[7:2]});
                rvalid_q  <= 1'b1;
            end
            if (rvalid_q && rready) begin
                rvalid_q  <= 1'b0;
                rd_pend_q <= 1'b0;
            end
        end
    end

    assign rvalid = rvalid_q;
    assign rdata  = rd_data_q;
    assign rresp  = 2'b00;

    wire _unused = &{awprot, arprot, 1'b0};

endmodule
`default_nettype wire
