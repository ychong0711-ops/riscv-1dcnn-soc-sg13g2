// -----------------------------------------------------------------------------
// uart.sv -- 8N1 UART with TX/RX FIFOs, AXI4-Lite slave interface
// Project : riscv-1dcnn-soc-sg13g2
//
// Register map (word-aligned):
//   0x00 DATA   R/W : W -> push TX FIFO (dropped if full)
//                     R -> pop RX FIFO  (valid when STATUS[0]==1)
//   0x04 STATUS R   : [0] rx_avail  [1] tx_busy (engine shifting)  [2] tx_full
//   0x08 CLKDIV R/W : clocks per UART bit (reset = UART_CLK_DIV param)
//                     50 MHz / 115200 baud ~= 434
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps
`default_nettype none

module uart #(
    parameter FIFO_DEPTH   = 16,
    parameter UART_CLK_DIV = 434        // 50 MHz / 115200 baud
) (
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
    input  wire        rready,

    input  wire        rxd,
    output wire        txd
);
    localparam REG_DATA   = 8'h00;
    localparam REG_STATUS = 8'h01;
    localparam REG_CLKDIV = 8'h02;

    // ------------------------------------------------------------------
    // AXI4-Lite slave shell (single outstanding, B one cycle after W).
    // Handles AW-then-W and W-then-AW orderings.
    // ------------------------------------------------------------------
    reg           wr_pend_q;
    reg           w_early_q;
    reg [7:0]     wr_addr_q;
    reg [31:0]    wr_data_q;
    reg [3:0]     wr_strb_q;
    reg           wr_commit_q;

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

    // ------------------------------------------------------------------
    // CLKDIV register
    // ------------------------------------------------------------------
    reg [15:0] clkdiv_q;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            clkdiv_q <= UART_CLK_DIV[15:0];
        else if (wr_commit_q && wr_addr_q == REG_CLKDIV && wr_strb_q[0])
            clkdiv_q <= (wr_data_q[15:0] < 16'd4) ? 16'd4 : wr_data_q[15:0];
    end

    // ------------------------------------------------------------------
    // TX FIFO
    // ------------------------------------------------------------------
    reg [7:0]  tx_mem [0:FIFO_DEPTH-1];
    reg [3:0]  tx_wp, tx_rp;
    reg [4:0]  tx_cnt;
    wire       tx_full  = (tx_cnt == FIFO_DEPTH);
    wire       tx_empty = (tx_cnt == 5'd0);
    wire       tx_push  = wr_commit_q && (wr_addr_q == REG_DATA) &&
                          wr_strb_q[0] && !tx_full;

    // ------------------------------------------------------------------
    // TX engine (10-bit shift register: start, data LSB-first, stop)
    // Load condition also gates the FIFO pop so a push into an empty FIFO
    // is never read in the same cycle it is written.
    // ------------------------------------------------------------------
    reg        tx_busy_q;
    reg [9:0]  tx_shift_q;
    reg [15:0] tx_div_q;
    reg [3:0]  tx_bit_q;
    wire       tx_load = ~tx_busy_q & ~tx_empty & ~tx_push;
    wire       tx_pop  = tx_load;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tx_busy_q  <= 1'b0;
            tx_shift_q <= 10'h3FF;
            tx_div_q   <= 16'd0;
            tx_bit_q   <= 4'd0;
        end else if (tx_load) begin
            tx_busy_q  <= 1'b1;
            tx_shift_q <= {1'b1, tx_mem[tx_rp], 1'b0}; // stop, data, start
            tx_div_q   <= 16'd0;
            tx_bit_q   <= 4'd0;
        end else if (tx_busy_q) begin
            if (tx_div_q == clkdiv_q - 16'd1) begin
                tx_div_q   <= 16'd0;
                tx_shift_q <= {1'b1, tx_shift_q[9:1]};
                tx_bit_q   <= tx_bit_q + 4'd1;
                if (tx_bit_q == 4'd9)
                    tx_busy_q <= 1'b0;
            end else
                tx_div_q <= tx_div_q + 16'd1;
        end
    end

    assign txd = tx_busy_q ? tx_shift_q[0] : 1'b1;

    // TX FIFO pointer / storage update
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tx_wp  <= 4'd0;
            tx_rp  <= 4'd0;
            tx_cnt <= 5'd0;
        end else begin
            if (tx_push) begin
                tx_mem[tx_wp] <= wr_data_q[7:0];
                tx_wp <= tx_wp + 4'd1;
            end
            if (tx_pop)
                tx_rp <= tx_rp + 4'd1;
            case ({tx_push, tx_pop})
                2'b10:   tx_cnt <= tx_cnt + 5'd1;
                2'b01:   tx_cnt <= tx_cnt - 5'd1;
                default: ;
            endcase
        end
    end

    // ------------------------------------------------------------------
    // RX : 2FF sync, start-edge detect, mid-bit sampling into RX FIFO
    // Sample points land at 0.5 (start), 1.5..8.5 (d0..d7), 9.5 (stop)
    // bit periods after the detected start edge (all bit centres).
    // ------------------------------------------------------------------
    reg [1:0]  rx_sync_q;
    reg        rx_idle_q;
    reg [15:0] rx_div_q;
    reg [3:0]  rx_bit_q;
    reg [7:0]  rx_shift_q;
    wire       rx_boundary = (rx_div_q == clkdiv_q - 16'd1) & ~rx_idle_q;
    wire       rx_done     = rx_boundary & (rx_bit_q == 4'd9) & rx_sync_q[1];

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rx_sync_q  <= 2'b11;
            rx_idle_q  <= 1'b1;
            rx_div_q   <= 16'd0;
            rx_bit_q   <= 4'd0;
            rx_shift_q <= 8'd0;
        end else begin
            rx_sync_q <= {rx_sync_q[0], rxd};
            if (rx_idle_q) begin
                if (rx_sync_q[1] == 1'b0) begin      // start bit edge
                    rx_idle_q  <= 1'b0;
                    rx_div_q   <= {1'b0, clkdiv_q[15:1]};  // half bit period
                    rx_bit_q   <= 4'd0;
                    rx_shift_q <= 8'd0;
                end
            end else if (rx_boundary) begin
                rx_div_q <= 16'd0;
                if (rx_bit_q == 4'd9) begin          // stop bit centre
                    rx_idle_q <= 1'b1;
                    rx_bit_q  <= 4'd0;
                end else begin
                    if (rx_bit_q != 4'd0)            // bit 0 = start bit centre
                        rx_shift_q <= {rx_sync_q[1], rx_shift_q[7:1]};
                    rx_bit_q <= rx_bit_q + 4'd1;
                end
            end else begin
                rx_div_q <= rx_div_q + 16'd1;
            end
        end
    end

    // ------------------------------------------------------------------
    // RX FIFO
    // ------------------------------------------------------------------
    reg [7:0] rx_mem [0:FIFO_DEPTH-1];
    reg [3:0] rx_wp, rx_rp;
    reg [4:0] rx_cnt;
    reg       rx_pop_q;
    wire      rx_full  = (rx_cnt == FIFO_DEPTH);
    wire      rx_empty = (rx_cnt == 5'd0);
    // Drop an incoming frame when full and no pop is freeing a slot.
    wire      rx_push  = rx_done && (!rx_full || rx_pop_q);

    // AXI read channel: accept AR, capture read data, RVALID next cycle
    reg        rd_pend_q;
    reg [31:0] rd_data_q;
    reg        rvalid_q;
    wire       ar_now = arvalid & arready;

    wire rx_pop = ar_now && (araddr[7:2] == REG_DATA[7:2]) && !rx_empty;

    function [31:0] uart_read_data;
        input [7:0] a;
        begin
            case (a)
                REG_DATA:   uart_read_data = {24'd0, rx_mem[rx_rp]};
                REG_STATUS: uart_read_data = {29'd0, tx_full, tx_busy_q, ~rx_empty};
                REG_CLKDIV: uart_read_data = {16'd0, clkdiv_q};
                default:    uart_read_data = 32'h0000_0000;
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
                rd_data_q <= uart_read_data({2'd0, araddr[7:2]});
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

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            rx_pop_q <= 1'b0;
        else
            rx_pop_q <= rx_pop;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rx_wp  <= 4'd0;
            rx_rp  <= 4'd0;
            rx_cnt <= 5'd0;
        end else begin
            if (rx_push) begin
                rx_mem[rx_wp] <= rx_shift_q;
                rx_wp <= rx_wp + 4'd1;
            end
            if (rx_pop_q)
                rx_rp <= rx_rp + 4'd1;
            case ({rx_push, rx_pop_q})
                2'b10:   rx_cnt <= rx_cnt + 5'd1;
                2'b01:   rx_cnt <= rx_cnt - 5'd1;
                default: ;
            endcase
        end
    end

    wire _unused = &{awprot, arprot, 1'b0};

endmodule
`default_nettype wire
