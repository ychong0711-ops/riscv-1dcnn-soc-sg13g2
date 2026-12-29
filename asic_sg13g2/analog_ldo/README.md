# Phase 4 (optional) — Analog block on the same IHP SG13G2 PDK

Scope (from the project design document): one analog block — **LDO voltage
regulator** (digital-core supply concept) **or** a **2-stage OTA** — designed
in `Xschem` + `ngspice`, laid out in `KLayout` on the SG13G2 PDK, and
validated pre- vs post-layout.

## Planned deliverables

1. `schematic/` — Xschem schematic (`.sch`) + symbol for the chosen block
2. `sim/` — ngspice testbenches: load/line regulation, transient load step,
   (LDO) PSRR; or (OTA) AC open-loop gain/PM, GBW, slew
3. `layout/` — KLayout layout with **Common-Centroid** matching for the
   input pair / pass-device array, DRC clean
4. `pex/` — parasitic extraction (PEX) netlist, **Netgen LVS match**
5. Comparison table: Pre-layout vs Post-layout **Phase Margin / PSRR / DC gain**

## Status

Scaffold only in this repository snapshot — the schematic/layout capture
requires the local Xschem + KLayout + PDK environment. The digital track
(Phase 1-3) is fully implemented and verified here.
