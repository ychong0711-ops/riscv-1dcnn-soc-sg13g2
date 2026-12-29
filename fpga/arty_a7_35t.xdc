# -----------------------------------------------------------------------------
# arty_a7_35t.xdc -- Digilent Arty A7-35T constraints for soc_fpga_top
# Project : riscv-1dcnn-soc-sg13g2
#
# 100 MHz board clock drives the SoC directly (UART CLKDIV = 868 for
# 115200 baud; see fpga/soc_fpga_top.sv).
# Pin assignments follow the Digilent Arty A7 master XDC - cross-check
# against your Vivado version if the board revision differs.
# -----------------------------------------------------------------------------

# 100 MHz single-ended clock
set_property -dict {PACKAGE_PIN E3 IOSTANDARD LVCMOS33} [get_ports clk]
create_clock -period 10.000 -name sys_clk_pin [get_ports clk]

# CPU reset button (active low)
set_property -dict {PACKAGE_PIN C12 IOSTANDARD LVCMOS33} [get_ports resetn]
set_property -dict {PULLUP true} [get_ports resetn]

# USB-UART bridge (FTDI)
set_property -dict {PACKAGE_PIN C4 IOSTANDARD LVCMOS33} [get_ports uart_rxd]
set_property -dict {PACKAGE_PIN D4 IOSTANDARD LVCMOS33} [get_ports uart_txd]

# Status LEDs
set_property -dict {PACKAGE_PIN H5 IOSTANDARD LVCMOS33} [get_ports led_trap]
set_property -dict {PACKAGE_PIN J5 IOSTANDARD LVCMOS33} [get_ports accel_irq]

# Timing / implementation notes:
#   - The design is fully synchronous to clk; set max_delay where needed.
#   - BRAM init reads fpga/firmware.hex (full 64 KB image) - copy
#     fw/build/firmware.hex here before synth, or add the file via
#     "Add Sources -> Add or create constraints/files".
set_property STEPS.SYNTH_DESIGN.ARGS.FLATTEN_HIERARCHY none [get_runs synth_1]
