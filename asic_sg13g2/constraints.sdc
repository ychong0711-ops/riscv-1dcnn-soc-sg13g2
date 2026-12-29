# -----------------------------------------------------------------------------
# constraints.sdc -- timing constraints for conv1d_asic_top (IHP SG13G2)
# Project : riscv-1dcnn-soc-sg13g2
#
# Reference clock targets: 40 MHz (25 ns) and 80 MHz (12.5 ns). The SPI pins
# are asynchronous inputs sampled in the clk domain (SCLK <= clk/4), so they
# get relaxed false-path style constraints on the sync stages.
# -----------------------------------------------------------------------------

create_clock -name clk -period 25.0 [get_ports {clk}]

set_clock_uncertainty 0.2 -setup [get_clocks {clk}]
set_clock_uncertainty 0.1 -hold  [get_clocks {clk}]

# SPI inputs are async to clk (mode-0 SPI, SCLK <= clk/4 per design doc);
# the 2FF synchronizers handle metastability.
set_input_delay 2.0 -clock clk [get_ports {spi_mosi spi_sclk spi_cs_n}]
set_output_delay 2.0 -clock clk [get_ports {spi_miso irq_o}]

set_false_path -from [get_ports {spi_sclk spi_cs_n spi_mosi}] \
               -to   [get_ports {spi_miso}]

set_driving_cell -lib_cell sg13g2_buf_1 [all_inputs]
set_load 0.01 [all_outputs]

set_max_fanout 16 [current_design]
set_max_transition 1.0 [current_design]
