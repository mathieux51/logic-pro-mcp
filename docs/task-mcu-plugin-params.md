# Task: MCU plug-in parameter editing

## Objective
Write any automatable plug-in parameter from the MCP. Controls-view AX sliders ignore writes
(`sliderNotActuable`), so use Mackie Control Plug-in Edit view: V-Pot turns, LCD readback.

## Progress
- [x] 2026-12-10 `logic_mixer.mcu_plugin_param` { strip, insert, param, value | choice, tolerance }; inspect mode without value
- [x] 2026-12-10 MCU buttons: V-Pot push, cursor keys, NAME/VALUE, modifiers
- [x] 2026-12-10 StateCache: long LCD writes spill into the lower row; lower-row write counter
- [x] 2026-12-10 Insert identity check via `Ins.N` (NAME/VALUE view) with Cursor Up/Down correction
- [x] 2026-12-10 Live use: full Alisa mix (Gain, Compressor x2, Tremolo, Tape Delay, ChromaVerb, Channel EQ, Adaptive Limiter)
- [x] 2026-12-10 Unit tests (cell parsing, abbreviation matching, fraction parsing, LCD spill) and registry census updates
- [ ] ChromaVerb Room Type (list param) did not move with single V-Pot ticks
- [x] 2026-12-10 Committed and pushed to main (no Linear ticket)

## Decisions
- Address by MCU strip + insert slot: Plug-in Channel view shows one slot across eight strips.
- Read values only after the lower row redraws; State A only within tolerance of the display.
- Deadline class `.long`: page walk scrolls one parameter per Cursor Right in Logic 13.0.

## Issues
- Missed/late Cursor Down redraws put the view on the wrong slot; fixed by the `Ins.N` check.
- `setup_control_surface` verification presses a real button and left a track muted once.
- Only one process can own the MCU port; old servers in other sessions hold the lock.

## Next Steps
Investigate list-parameter stepping (ChromaVerb Room Type).
