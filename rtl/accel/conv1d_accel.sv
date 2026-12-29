// -----------------------------------------------------------------------------
// conv1d_accel.sv -- Q1.15 1D-CNN convolution hardware accelerator (core IP)
// Project : riscv-1dcnn-soc-sg13g2
//
// Operation:
//   * Input  : N samples (Q1.15, int16), N = CFG[7:0]   (reset default 128)
//   * Kernel : K taps x 4 output channels, K = CFG[11:8] (reset default 5)
//   * Output : out_len = N - K + 1 samples x 4 channels; results are read
//              through a flat index: OUT_ADDR = n*4 + c (one Q1.15 channel
//              result per OUT_DATA read, zero-extended to 32 bit).
//   * 4 parallel MAC units (mac_q15), one per output channel.
//   * Post-processing per channel: y = sat16(acc >>> 15), ReLU (y<0 -> 0).
//
// Cycle behaviour (default N=128, K=5): one MAC tap per clock per channel,
// one extra store cycle per output -> out_len*(K+1)+1 busy cycles.
//
// MMIO register map (base + offset, word aligned):
//   0x00 CTRL      R/W  : [0] start (1 = pulse start) [1] irq_en [2] soft_reset
//   0x04 STATUS    R/W1C: [0] busy (RO)  [1] done (write 1 to clear)
//   0x08 CFG       R/W  : [7:0] input_len (def 128)  [11:8] kernel_size (def 5)
//   0x0C CYCLE_CNT R    : HW-measured cycles from start accept to done
//   0x10 IN_DATA   W    : push one input sample (auto-incrementing pointer,
//                         pointer auto-resets when a computation completes)
//   0x14 WEIGHT    W    : push one kernel weight, tap-major order:
//                         for k in 0..K-1: for c in 0..3: write w[c][k]
//                         pointer auto-resets when a computation completes
//   0x18 OUT_ADDR  W    : flat output index n*4+c to read
//   0x1C OUT_DATA  R    : Q1.15 result of OUT_ADDR (16-bit, zero-extended)
//
// Writes to IN_DATA / WEIGHT and CTRL.start are ignored while busy.
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps
`default_nettype none

module conv1d_accel #(
    parameter XBUF_WORDS = 256,          // input buffer  (16-bit words)
    parameter OBUF_WORDS = 1024,         // output buffer (16-bit x 4ch x 256)
    parameter WBUF_WORDS = 64            // weights: 4ch x up to 16 taps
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

    output wire        irq               // level: irq_en & done
);
    localparam REG_CTRL      = 8'h00;
    localparam REG_STATUS    = 8'h01;
    localparam REG_CFG       = 8'h02;
    localparam REG_CYCLE_CNT = 8'h03;
    localparam REG_IN_DATA   = 8'h04;
    localparam REG_WEIGHT    = 8'h05;
    localparam REG_OUT_ADDR  = 8'h06;
    localparam REG_OUT_DATA  = 8'h07;

    // ------------------------------------------------------------------
    // AXI4-Lite slave shell (single outstanding, B one cycle after W).
    // Handles both AW-then-W and W-then-AW orderings (AXI4-Lite allows
    // WVALID before AWREADY).
    // ------------------------------------------------------------------
    reg           wr_pend_q;    // AW captured, awaiting W
    reg           w_early_q;    // W captured, awaiting AW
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
                wr_data_q <= wdata;          // early W: latch until AW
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
    // Configuration / status registers
    // ------------------------------------------------------------------
    reg [7:0]  cfg_len_q;     // input length N
    reg [3:0]  cfg_k_q;       // kernel size K
    reg        irq_en_q;
    reg        done_q;

    // output length = N - K + 1 (0 when invalid)
    wire [8:0] out_len_c = (cfg_k_q == 4'd0 || cfg_len_q < {4'd0, cfg_k_q}) ?
                           9'd0 : ({1'b0, cfg_len_q} - {5'd0, cfg_k_q} + 9'd1);

    // ------------------------------------------------------------------
    // Engine state machine : IDLE -> LOAD_DATA -> COMPUTE -> DONE
    // ------------------------------------------------------------------
    localparam S_IDLE = 2'd0, S_LOAD = 2'd1, S_COMP = 2'd2, S_DONE = 2'd3;

    reg [1:0]  state_q;
    reg        busy_q;
    reg [31:0] cyc_cnt_q;
    reg [7:0]  n_idx_q;                  // output sample index
    reg [3:0]  k_idx_q;                  // tap index 0..K
    reg signed [15:0] xdata_q;           // xbuf sync-read data register
    reg [8:0]  xaddr_q;                  // xbuf read address

    wire ctrl_start    = wr_commit_q && (wr_addr_q == REG_CTRL) &&
                         wr_strb_q[0] && wr_data_q[0] && !busy_q;
    wire ctrl_soft_rst = wr_commit_q && (wr_addr_q == REG_CTRL) &&
                         wr_strb_q[0] && wr_data_q[2];
    wire done_w1c      = wr_commit_q && (wr_addr_q == REG_STATUS) &&
                         wr_strb_q[0] && wr_data_q[1];
    wire done_flush    = (state_q == S_DONE);

    // Config / IRQ-enable register writes (done_q is driven only by the
    // sequencer below, including the STATUS W1C clear).
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cfg_len_q <= 8'd128;
            cfg_k_q   <= 4'd5;
            irq_en_q  <= 1'b0;
        end else if (wr_commit_q) begin
            case (wr_addr_q)
                REG_CFG: begin
                    if (wr_strb_q[0]) cfg_len_q <= wr_data_q[7:0];
                    if (wr_strb_q[1]) cfg_k_q   <= wr_data_q[11:8];
                end
                REG_CTRL: if (wr_strb_q[0])
                    irq_en_q <= wr_data_q[1];
                default: ;
            endcase
        end
    end

    // ------------------------------------------------------------------
    // Buffers
    // ------------------------------------------------------------------
    reg [15:0] xbuf [0:XBUF_WORDS-1];    // input samples (1W + 1 sync R)
    reg [15:0] wmem [0:WBUF_WORDS-1];    // weights as flops (multi-read)
    reg [15:0] obuf [0:OBUF_WORDS-1];    // output results (async read)

    reg [7:0]  x_wptr_q;                 // IN_DATA write pointer
    reg [5:0]  w_widx_q;                 // WEIGHT write pointer
    reg [9:0]  oaddr_q;                  // OUT_ADDR (flat n*4+c)

    // IN_DATA buffer + write pointer (pointer resets on start/soft-reset/done)
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            x_wptr_q <= 8'd0;
        else begin
            if (wr_commit_q && !busy_q && (wr_addr_q == REG_IN_DATA) &&
                wr_strb_q[0]) begin
                xbuf[x_wptr_q] <= wr_data_q[15:0];
                x_wptr_q <= x_wptr_q + 8'd1;
            end
            if (ctrl_soft_rst || ctrl_start || done_flush)
                x_wptr_q <= 8'd0;
        end
    end

    // WEIGHT buffer + write pointer (same reset policy)
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            w_widx_q <= 6'd0;
        else begin
            if (wr_commit_q && !busy_q && (wr_addr_q == REG_WEIGHT) &&
                wr_strb_q[0]) begin
                wmem[w_widx_q] <= wr_data_q[15:0];
                w_widx_q <= w_widx_q + 6'd1;
            end
            if (ctrl_soft_rst || ctrl_start || done_flush)
                w_widx_q <= 6'd0;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            oaddr_q <= 10'd0;
        else if (wr_commit_q && (wr_addr_q == REG_OUT_ADDR) && wr_strb_q[0])
            oaddr_q <= wr_data_q[9:0];
    end

    // ------------------------------------------------------------------
    // MAC datapath
    // ------------------------------------------------------------------
    wire signed [15:0] w0 = wmem[{k_idx_q, 2'b00}];
    wire signed [15:0] w1 = wmem[{k_idx_q, 2'b01}];
    wire signed [15:0] w2 = wmem[{k_idx_q, 2'b10}];
    wire signed [15:0] w3 = wmem[{k_idx_q, 2'b11}];

    // accumulate on tap cycles, clear on LOAD and on the per-output store
    wire mac_en  = (state_q == S_COMP) && (k_idx_q < cfg_k_q);
    wire mac_clr = (state_q == S_LOAD) ||
                   ((state_q == S_COMP) && (k_idx_q == cfg_k_q));

    wire signed [39:0] acc0, acc1, acc2, acc3;

    mac_q15 u_mac0 (.clk(clk), .rst_n(rst_n), .clr(mac_clr), .en(mac_en),
                    .a(w0), .b(xdata_q), .acc(acc0));
    mac_q15 u_mac1 (.clk(clk), .rst_n(rst_n), .clr(mac_clr), .en(mac_en),
                    .a(w1), .b(xdata_q), .acc(acc1));
    mac_q15 u_mac2 (.clk(clk), .rst_n(rst_n), .clr(mac_clr), .en(mac_en),
                    .a(w2), .b(xdata_q), .acc(acc2));
    mac_q15 u_mac3 (.clk(clk), .rst_n(rst_n), .clr(mac_clr), .en(mac_en),
                    .a(w3), .b(xdata_q), .acc(acc3));

    // Q1.15 post-processing : arithmetic shift, saturate, ReLU
    function [15:0] q15_post;
        input signed [39:0] a;
        reg signed [39:0] t;
        reg [15:0] r;
        begin
            t = a >>> 15;
            if (t > 40'sd32767)
                r = 16'h7FFF;
            else if (t < -40'sd32768)
                r = 16'h8000;
            else
                r = t[15:0];
            if (t[39])                       // negative -> ReLU clamp
                r = 16'h0000;
            q15_post = r;
        end
    endfunction

    wire [15:0] r0 = q15_post(acc0);
    wire [15:0] r1 = q15_post(acc1);
    wire [15:0] r2 = q15_post(acc2);
    wire [15:0] r3 = q15_post(acc3);

    // xbuf read port (single driver): xdata_q(t+1) = xbuf[xaddr_q(t)]
    always @(posedge clk) begin
        xdata_q <= xbuf[xaddr_q[7:0]];
    end

    // ------------------------------------------------------------------
    // Engine sequencer
    // Address pipeline invariant:
    //   during tap k of output n : xdata_q == x[n+k], xaddr_q == n+k+1
    //   during store of output n : xaddr_q == (n+1)   (preload for tap0)
    // ------------------------------------------------------------------
    wire store_cycle = (state_q == S_COMP) && (k_idx_q == cfg_k_q);
    wire last_out    = (n_idx_q == out_len_c[7:0] - 8'd1);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state_q   <= S_IDLE;
            busy_q    <= 1'b0;
            cyc_cnt_q <= 32'd0;
            n_idx_q   <= 8'd0;
            k_idx_q   <= 4'd0;
            xaddr_q   <= 9'd0;
            done_q    <= 1'b0;
        end else begin
            // STATUS done W1C (a completing S_DONE below takes priority)
            if (done_w1c)
                done_q <= 1'b0;
            case (state_q)
                S_IDLE: begin
                    if (ctrl_start) begin
                        busy_q    <= 1'b1;
                        done_q    <= 1'b0;
                        cyc_cnt_q <= 32'd0;
                        n_idx_q   <= 8'd0;
                        k_idx_q   <= 4'd0;
                        xaddr_q   <= 9'd0;       // preload x[0] during LOAD
                        state_q   <= (out_len_c == 9'd0) ? S_DONE : S_LOAD;
                    end
                end

                S_LOAD: begin
                    cyc_cnt_q <= cyc_cnt_q + 32'd1;
                    xaddr_q   <= 9'd1;           // feed tap1 while tap0 runs
                    state_q   <= S_COMP;
                end

                S_COMP: begin
                    cyc_cnt_q <= cyc_cnt_q + 32'd1;
                    if (store_cycle) begin
                        obuf[{n_idx_q, 2'b00}] <= r0;
                        obuf[{n_idx_q, 2'b01}] <= r1;
                        obuf[{n_idx_q, 2'b10}] <= r2;
                        obuf[{n_idx_q, 2'b11}] <= r3;
                        k_idx_q <= 4'd0;
                        n_idx_q <= n_idx_q + 8'd1;
                        xaddr_q <= xaddr_q + 9'd1;   // n+1 -> n+2
                        if (last_out)
                            state_q <= S_DONE;
                    end else begin
                        k_idx_q <= k_idx_q + 4'd1;
                        if (k_idx_q == cfg_k_q - 4'd1)
                            xaddr_q <= {1'b0, n_idx_q} + 9'd1;  // wrap to n+1
                        else
                            xaddr_q <= xaddr_q + 9'd1;
                    end
                end

                S_DONE: begin
                    busy_q   <= 1'b0;
                    done_q   <= 1'b1;
                    state_q  <= S_IDLE;
                end

                default: state_q <= S_IDLE;
            endcase
        end
    end

    assign irq = irq_en_q & done_q;

    // ------------------------------------------------------------------
    // AXI read channel : capture read data at AR accept, RVALID next cycle
    // ------------------------------------------------------------------
    reg        rd_pend_q;
    reg [31:0] rd_data_q;
    reg        rvalid_q;
    wire       ar_now = arvalid & arready;

    function [31:0] accel_read_data;
        input [7:0] a;
        begin
            case (a)
                REG_CTRL:      accel_read_data = {30'd0, 1'b0, irq_en_q};
                REG_STATUS:    accel_read_data = {30'd0, done_q, busy_q};
                REG_CFG:       accel_read_data = {20'd0, cfg_k_q, cfg_len_q};
                REG_CYCLE_CNT: accel_read_data = cyc_cnt_q;
                REG_IN_DATA:   accel_read_data = {24'd0, x_wptr_q};
                REG_WEIGHT:    accel_read_data = {26'd0, w_widx_q};
                REG_OUT_ADDR:  accel_read_data = {22'd0, oaddr_q};
                REG_OUT_DATA:  accel_read_data = {16'd0, obuf[oaddr_q]};
                default:       accel_read_data = 32'h0000_0000;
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
                rd_data_q <= accel_read_data({2'd0, araddr[7:2]});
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

    wire _unused = &{awprot, arprot, wr_strb_q[3:2], 1'b0};

endmodule
`default_nettype wire
