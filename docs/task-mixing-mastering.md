# Task: mixing and mastering through the MCP server

## Objective

Let Claude mix and master in Logic Pro 13.0 (build 7801) through this fork:

1. Insert EQ and compression on any track, and set their main parameters.
2. Send tracks to a bus with a reverb on the Aux.
3. Write volume automation.
4. Put a mastering chain on the Stereo Out: MultiMeter, Exciter, Linear Phase EQ, MultiMeter, Stereo Spread, Multipressor, MultiMeter, Adaptive Limiter.

## Progress

- [x] 2026-12-02 Updated Logic Pro 11.2.2 to 13.0 (7801)
- [x] 2026-12-02 Forked MongLong0214/logic-pro-mcp to mathieux51/logic-pro-mcp
- [x] 2026-12-02 Release build OK. Baseline `swift test`: 8472 tests, 17 issues (7 known), before any change
- [x] 2026-12-03 Registered `logic-pro` (user scope). Added `--request-permissions` (upstream never prompts). All permissions granted
- [x] 2026-12-03 Signed builds (`Scripts/build-signed.sh`): TCC grants survive rebuilds
- [x] 2026-12-03 Live baseline: Channel EQ `insert_verified` and legacy `insert_plugin` (Compressor, Exciter, MultiMeter, ChromaVerb) verified on Logic 13.0
- [x] 2026-12-03 Fixed legacy `insert_plugin` readback for short slot labels: Multipr, Linear EQ, Spread, AdLimit, Space D (measured live)
- [ ] Sends: blocked on track/strip association (needs 2+ tracks, Logic frontmost, focus on header rail or Mixer strip; AX focus setters are ignored by Logic)
- [ ] G1: widen `insert_verified` allowlist (mastering chain and reverbs)
- [ ] G2: writable Compressor parameters beyond `threshold` (ratio, attack, release, makeup)
- [ ] G3: sends to a bus with Aux creation, verified live
- [ ] G4: insert on Aux and Stereo Out strips
- [ ] G5: volume automation writes
- [ ] G6: mastering chain in one call (or channel strip setting load)

## Decisions

- Build from source; published binaries are unsigned.
- Keep upstream's verify-by-readback contract for every new write.

## Issues

- Unsigned source builds: each rebuild changes the binary's code hash, so macOS may drop the grants. Fix: sign with a stable local identity.
- Baseline failures not yet listed; rerun failures only before comparing.

- Upstream live-qualifies only 17 of 138 operations on Logic 13.0. Plugin inserts, parameter writes and sends are implemented but never ran live there.
- `insert_verified` allowlist: Gain, Channel EQ, Compressor only (`AccessibilityChannel+VerifiedPlugins.swift`, `insertableAllowlist`).
- Compressor: only `threshold` is verified-writable.
- Automation: only the track mode (read/touch/latch/write/trim) can be set. No point writing.

## Next Steps

- Confirm a real header click restores association focus, then implement it via CGEvent.
- Volume automation: click points on the lane (bars mapped from playhead positions), verify by moving the playhead in Read mode and reading the header value (confirmed: header follows the curve without playback).
- Stereo Out mastering chain via `insert_plugin`.
