# Task: Logic MCP speed without losing reliability

## Objective
Cut the time of `mixer.mcu_plugin_param` (11.6 s for one parameter, measured 2026-12-10) and the
slow paths seen while mixing, keeping every identity check and readback.

## Progress
- [x] 2026-12-10 Event-driven LCD waits: StateCache resumes continuations on each LCD write
      (`waitForMCUDisplayWrite`), replacing 10-25 ms polling across actor hops
- [x] 2026-12-10 Two press timeouts: 1.5 s for presses that must redraw, 0.6 s for presses that
      may legitimately do nothing (Cursor Left on page one, Cursor Right on the last page)
- [x] 2026-12-10 Quiet window 250 ms -> 120 ms, checked against measured redraw bursts (0-67 ms)
- [x] 2026-12-10 Insert reached by `Ins.N` in Plug-in Edit view; the 15 blind Cursor Up rewind
      only runs when the strip's shown slot is empty
- [x] 2026-12-10 Assignment mode read from Logic's button LEDs; the Pan reset is skipped when
      Logic reports Plug-in mode off
- [x] 2026-12-10 Batch: `changes` array, one navigation and one identity check per insert; the
      current page is checked before rewinding
- [x] 2026-12-10 "Page n/m" overlay (about 2 s) no longer waited out: covered cells are read as
      hidden, pages with hidden cells never count as repeats, and the overlay is waited for only
      on full-page jumps, the last page, or a second pass when a first pass found nothing
- [x] 2026-12-10 `setup_control_surface`: State A from MCU feedback younger than 5 s, without
      opening the Setup window (measured 0 s instead of about 3 s)
- [x] 2026-12-10 MCU after a server restart: the router waits up to 12 s for Logic's first
      feedback on a freshly published port (Logic re-pairs on its own in under 10 s) instead of
      refusing and requiring the Setup window
- [x] 2026-12-10 `insert_plugin`: a refusal for a hidden Mixer reveals it through the verified
      visibility operation and retries once
- [x] 2026-12-10 `export_run` bounce helper: keyboard-only save panel (Cmd+A name, Go to Folder,
      Return) instead of coordinates calibrated on Logic 12.2; save panel polled instead of a
      fixed 2.5 s sleep; artifact freshness allows 2 s of file-system timestamp truncation
- [x] 2026-12-10 Dev build speed: debug builds rebuild in about 5-13 s (release is about 150 s,
      whole-module optimization); iterate against `.build/debug`, no module split needed
- [ ] Live check of the `insert_plugin` auto-reveal and the keyboard bounce helper (both need
      Logic frontmost; not run while the machine was in use)
- [x] 2026-12-14 Live mastering run ("Blues hivernal"): keyboard bounce helper worked once, then
      failed 4 times with the save panel left in the last-used folder (see Issues)
- [x] 2026-12-14 `mcu_plugin_param` refuses when the Plug-in Edit info row names a different
      track than the requested strip (a limiter write had landed on another track's compressor)
- [x] 2026-12-14 `setup_control_surface`: an installed but unselected Mackie Control no longer
      leaves Logic's "add a Mackie Control #2?" alert open; it is cancelled and reported as
      `existing_device_unselected`

## Measurements (Logic 13.0, 2026-12-10)
| Case | Before | After |
|---|---|---|
| One parameter (Adaptive Limiter gain) | 11.6 s | 1.7 s |
| Three parameters, one insert | about 35 s (3 calls) | 4.5 s |
| Two parameters, compressor | about 23 s (2 calls) | 3.0-3.3 s |
| Inspect ChromaVerb (68 parameters) | incomplete, 99 s at the 48-page cap | 15 s, complete |
| `setup_control_surface` when already bound | about 3 s | 0 s |
| Press reaction (187 presses) | | p50 9 ms, p95 48 ms, max 1.18 s |

## Decisions
- Correction to the review: `setup_control_surface` never presses an MCU button; it waits for
  feedback. The muted track seen earlier came from somewhere else and is not addressed here.
- The 0.6 s "may react" timeout can only end a page walk early, which ends in a refusal, never a
  write to the wrong parameter; every write still requires the `Ins.N` match.
- Replies carry `elapsed_ms`, `phases`, `reaction_ms` and redraw-burst stats so the timeouts can
  be re-checked against Logic's behaviour.

## Issues
- An overlay-covered page was taken as a repeat and ended ChromaVerb's list early; fixed by never
  treating a page with hidden cells as a repeat.

- 2026-12-14 Bounce helper: after Cmd+Shift+G the typed staging path never reaches the Go to
  Folder field (sheet seen open and empty), so Return bounces into the last-used folder and the
  helper times out. Selecting the field first (Cmd+A, Delete) was added but did not fix it live;
  AppleScript `keystroke` into the same sheet works.
- 2026-12-14 MCU after a server restart: Logic kept sending feedback to an older server process
  (a Dec 10 session) holding the same port name; health still reported every endpoint as owned
  by this server. Stopping the old process fixed it.
- 2026-12-14 Readback of the last LCD column can be truncated ("23.0dB" read as "3.0 dB"), so a
  set on that column oscillates instead of converging.
- 2026-12-14 Single-step page walks: Logic 13 shifts Plug-in Edit pages by one parameter, so a
  6-page Channel EQ is reported as about 36 overlapping windows.

## Next Steps
- Fix the bounce helper's Go to Folder typing (try AppleScript keystroke or a longer focus wait).
- Read the last LCD column without truncation.
- Run the two UI-driven live checks with Logic in front.
