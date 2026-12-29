// -----------------------------------------------------------------------------
// mac_q15.sv -- Single Q1.15 MAC (Multiply-Accumulate) unit
// Project : riscv-1dcnn-soc-sg13g2 (conv1d_accel core datapath)
//
// Accumulates raw 16x16->32 signed products in a 40-bit accumulator
// (Q2.30 domain). Post-processing (>>15, saturate, ReLU) is done by the
// caller on the final acc value, so the golden SW model must replicate:
//     acc = sum( w * x )            (exact integer math)
//     y   = sat16( acc >>> 15 )     (floor semantics = arithmetic shift)
//     out = max(y, 0)               (ReLU)
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps
`default_nettype none

module mac_q15 (
    input  wire               clk,
    input  wire               rst_n,
    input  wire               clr,     // synchronous accumulator clear (prio 1)
    input  wire               en,      // accumulate on this edge
    input  wire signed [15:0] a,       // weight   (Q1.15)
    input  wire signed [15:0] b,       // sample   (Q1.15)
    output reg  signed [39:0] acc      // Q2.30 accumulator, 40-bit
);

    wire signed [31:0] prod = a * b;   // Q2.30 product

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            acc <= 40'sd0;
        else if (clr)
            acc <= 40'sd0;
        else if (en)
            acc <= acc + $signed({{8{prod[31]}}, prod}); // 40-bit sign-ext
    end

endmodule
`default_nettype wire
