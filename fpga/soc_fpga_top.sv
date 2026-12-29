// -----------------------------------------------------------------------------
// soc_fpga_top.sv -- FPGA wrapper of soc_top for Digilent Arty A7-35T
// Project : riscv-1dcnn-soc-sg13g2
//
// The Arty A7 board clock is 100 MHz, so the UART divider is set to
// 100e6 / 115200 = 868. Everything else is identical to the simulated
// soc_top. BRAM is initialized from "firmware.hex" (full 64 KB image built
// by `make fw`); place a copy of fw/build/firmware.hex in the Vivado project
// sources so $readmemh picks it up at synthesis time.
// -----------------------------------------------------------------------------
`timescale 1ns / 1ps
`default_nettype none

module soc_fpga_top (
    input  wire clk,          // 100 MHz board oscillator (E3)
    input  wire resetn,       // CPU_RESETN button, active low (C12)
    input  wire uart_rxd,     // FTDI UART (C4)
    output wire uart_txd,     // FTDI UART (D4)
    output wire led_trap,     // LD4: CPU trap indicator
    output wire accel_irq     // LD5: accelerator done interrupt
);
    soc_top #(
        .UART_CLK_DIV(868)    // 100 MHz / 115200 baud
    ) u_soc (
        .clk      (clk),
        .resetn   (resetn),
        .uart_rxd (uart_rxd),
        .uart_txd (uart_txd),
        .accel_irq(accel_irq),
        .led_trap (led_trap)
    );
endmodule
`default_nettype wire
