-- Run from the repository root: luajit tests/tour_laps_spec.lua
-- The lap route's invariants and stability checks (tests/laps.lua) under the opt-in tour order (docs/design.md §4.6).
dofile("tests/laps.lua").Tour(7, 12)
