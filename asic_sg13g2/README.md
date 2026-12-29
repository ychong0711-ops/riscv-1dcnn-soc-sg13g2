# Phase 3 — IHP SG13G2 130nm RTL-to-GDSII (ASIC track)

Target: implement `conv1d_asic_top` (the SPI-wrapped Q1.15 1D-CNN
accelerator, pin-count optimized for a small package) on the
**IHP-Open-PDK SG13G2** (130 nm BiCMOS, open-source) using **LibreLane**
(formerly OpenLane 2) with the Yosys → OpenROAD → KLayout → Netgen flow.

The wrapper was verified functionally before tape-out prep:
`tb/test_asic_spi.py` runs a full convolution through the SPI protocol and
checks all outputs bit-exactly against the Python golden model
(`make test-spi`). CYCLE_CNT over SPI reads back exactly the theoretical
`out_len*(K+1)+1` value.

## Flow

1. Install [LibreLane](https://github.com/librelane/librelane) and the
   [IHP-Open-PDK](https://github.com/IHP-GmbH/IHP-Open-PDK) (SG13G2 family).
2. Run the flow:

```bash
cd asic_sg13g2
librelane config.json          # 40 MHz reference run
# 80 MHz run: change CLOCK_PERIOD to 12.5 in config.json and rerun
```

(Older OpenLane 2 installations: `openlane --pdk-family ihp-sg13g2 config.json`.)

3. Collect results into `results/`:

```bash
python3 collect_ppa.py results/*.json --out results/ppa_summary.md
```

## Deliverables to capture per clock target

| Metric | Source report |
| :--- | :--- |
| STA Setup / Hold slack | `report_timing` / OpenROAD timing reports |
| Core + Die area (µm²) | floorplanning / `report_design_area` |
| Standard cell density (%) | `report_design` (utilization) |
| Estimated power (mW) | OpenROAD `report_power` |
| DRC clean | KLayout DRC / Magic |
| LVS match | Netgen |
| GDSII snapshot | `results/final/gds/conv1d_asic_top.gds` (view in KLayout) |

## Design notes

* 32-bit SPI frames, mode 0; `SCLK <= clk/4` constraint is documented in the
  RTL header and reflected in `constraints.sdc`.
* Single clock domain: all SPI inputs are 2FF-synchronized; no CDC.
* The core consumes ~1.3 kgelib cells worth of flops (input/output buffers
  are the dominant area); buffers can be moved to SG13G2 SRAM macros as a
  follow-up to shrink the die.
* `analog_ldo/` holds the optional Phase-4 analog extension scaffold.
