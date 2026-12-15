import Foundation

/// Plug-in parameter editing through Mackie Control Plug-in Edit view.
///
/// Logic's Controls-view sliders ignore AXValue/AXIncrement writes (see
/// `ControlsViewBooleanParameterWriter.LocatorFailure.sliderNotActuable`), but Apple documents
/// that a Mackie Control can edit every automatable plug-in parameter: in Plug-in Edit view the
/// LCD upper row names eight parameters, the lower row shows their values as text, a V-Pot turn
/// changes its parameter, and Cursor Left/Right pages through the list.
///
/// The target is a strip of the current MCU bank (`strip`, 0-7) and an insert slot (`insert`,
/// 0-14). Plug-in Channel view shows one slot across the eight strips and a strip's V-Pot push
/// opens that strip's plug-in; in Plug-in Edit view Cursor Up/Down moves to the previous/next
/// insert and the NAME/VALUE view names the open one (`Ins.N`). Every write happens only after
/// that number reads the requested slot. Readback is the LCD lower row: a tick only counts once
/// Logic redraws that row, and a change is State A only when the displayed value lands within
/// tolerance of the request.
///
/// Several parameters of one insert can be set in one call (`changes`), which pays for the
/// navigation and the identity check once.
extension MCUChannel {
    /// One parameter cell of the 56-character LCD: 8 cells of 7 characters.
    struct PluginEditCell: Sendable {
        let column: Int
        let name: String
        let display: String

        var value: Double? { MCUChannel.parseDisplayNumber(display) }
    }

    /// One requested change: a numeric `value` or a list `choice` for the parameter `param`.
    struct PluginEditChange: Sendable {
        let param: String
        let value: Double?
        let choice: String?
        let tolerance: Double?
    }

    static let pluginEditCellWidth = 7
    static let pluginSlotCount = 15
    /// Measured 2026-12-10 (Logic 13.0): Cursor Right can scroll Plug-in Edit view by ONE
    /// parameter, so reaching a plug-in's last parameter can take as many presses as it has
    /// parameters.
    static let pluginEditMaxPages = 128
    static let pluginEditMaxTicks = 600
    static let pluginEditRedrawTimeoutMs = 400
    /// How long the display must stay unwritten before a read counts as one finished redraw.
    /// Replies report `redraw_burst_ms_max` so this can be checked against Logic's actual bursts.
    static let pluginEditQuietWindow = 0.12
    /// A press that must change the display (entering a mode, opening an insert).
    static let pluginEditMustReactTimeout = 1.5
    /// A press that may legitimately change nothing (Cursor Left on page one, Cursor Right on the
    /// last page). Measured 2026-12-10 (Logic 13.0, 187 presses): reaction p50 9 ms, p95 48 ms,
    /// one outlier at 1.18 s on a must-react press. A missed late reaction here can only end a
    /// walk early, which ends in a refusal, never a write to the wrong parameter.
    static let pluginEditMayReactTimeout = 0.6

    func executeMCUPluginParam(_ params: [String: String]) async -> ChannelResult {
        let operation = "mixer.mcu_plugin_param"
        func refuse(_ hint: String) -> ChannelResult {
            .error(HonestContract.encodeStateC(
                error: .invalidParams, hint: "\(operation) \(hint)",
                extras: ["operation": operation, "channel": "MCU", "write_attempted": false]
            ))
        }
        guard let insertText = params["insert"], let insert = Int(insertText),
              (0..<Self.pluginSlotCount).contains(insert) else {
            return refuse("requires 'insert' as an Int in 0...14 (the insert slot, 0 = first)")
        }
        let stripParam = params["strip"].flatMap(Int.init)
        let strip = stripParam ?? 0
        guard (0...7).contains(strip) else { return refuse("'strip' must be 0...7 (the strip in the current MCU bank)") }

        let changes: [PluginEditChange]
        switch Self.parseChanges(params) {
        case .success(let parsed): changes = parsed
        case .failure(let hint): return refuse(hint.message)
        }

        var extras: [String: Any] = ["operation": operation, "channel": "MCU", "insert": insert, "strip": strip]
        let started = Date()
        var timing = PluginEditTiming()
        var phases: [String] = []
        func mark(_ name: String) { phases.append("\(name)@\(Int(Date().timeIntervalSince(started) * 1000))") }

        // Select the channel strip with the MCU's own Select button, so the edit cannot land on
        // whichever strip Logic happened to have selected.
        if stripParam != nil {
            await pressButton(.select, strip: strip)
            await waitForQuietDisplay(timing: &timing)
        }

        // Pressing Plug-in while already in Plug-in mode does not return to Plug-in Channel view,
        // so leave that mode first. Logic lights the active assignment button; when it reports
        // Plug-in off, the reset is skipped. An unreported LED is treated as possibly on.
        let pluginLED = await cache.mcuAssignmentLEDs[MCUProtocol.ButtonFunction.assignPlugin.rawValue]
        extras["plugin_mode_led_before"] = pluginLED.map { $0 ? "on" : "off" } ?? "unreported"
        if pluginLED != false {
            await leavePluginEdit(timing: &timing)
        }

        guard await pressAndWaitForRedraw(.assignPlugin, timeout: Self.pluginEditMustReactTimeout, timing: &timing) else {
            for (k, v) in await mcuConnectionExtrasForPluginEdit() { extras[k] = v }
            extras["write_attempted"] = false
            return .error(HonestContract.encodeStateC(
                error: .readbackUnavailable,
                hint: "Logic did not redraw the MCU LCD after the Plug-in assignment button. Run logic_system.setup_control_surface and make sure Logic's Mackie Control surface is bound to this server.",
                extras: extras
            ))
        }

        // Plug-in Channel view shows the plug-in of ONE slot on each strip. Any occupied slot
        // will do to enter Plug-in Edit view, because the exact insert is reached there by the
        // number Logic shows. Only when the strip's shown slot is empty, rewind to slot one.
        var channelView = await displayRows()
        if Self.isEmptySlot(Self.cell(channelView, strip).display) {
            for _ in 0..<Self.pluginSlotCount { await pressButton(.cursorUp) }
            await waitForQuietDisplay(timing: &timing)
            channelView = await displayRows()
        }
        extras["channel_view"] = ["upper": channelView.upper, "lower": channelView.lower]
        let slotCell = Self.cell(channelView, strip)
        if Self.isEmptySlot(slotCell.display) {
            await leavePluginEdit(timing: &timing)
            extras["write_attempted"] = false
            return .error(HonestContract.encodeStateC(
                error: .elementNotFound,
                hint: "strip \(strip) (\(slotCell.name)) shows no plug-in in Plug-in Channel view",
                extras: extras
            ))
        }
        guard await pressAndWaitForRedraw(.vpotSelect, strip: strip, timeout: Self.pluginEditMustReactTimeout, timing: &timing) else {
            await leavePluginEdit(timing: &timing)
            extras["write_attempted"] = false
            return .error(HonestContract.encodeStateC(
                error: .readbackUnavailable,
                hint: "Logic did not redraw the MCU LCD after opening strip \(strip)'s plug-in.",
                extras: extras
            ))
        }
        mark("opened")
        // Logic redraws the names first and the values a moment later; a read in between pairs
        // new names with the channel view's values. Wait for the values row to leave that view.
        let valuesDeadline = Date().addingTimeInterval(2.0)
        while Date() < valuesDeadline, await displayRows().lower == channelView.lower {
            _ = await waitForWrite(timeout: valuesDeadline.timeIntervalSinceNow)
        }
        await waitForQuietDisplay(timing: &timing)

        mark("values_settled")
        // Identity. NAME/VALUE is a latched toggle: in its other state the upper row shows
        // `Track n "name" Ins.n "plugin"`, the only place the LCD names the open insert, so two
        // slots holding the same plug-in (measured 2026-12-10: two Channel EQs) are told apart.
        // Cursor Up/Down there moves between inserts, so the requested slot is reached by the
        // number Logic itself shows, before anything is written.
        var infoRow = await displayRows().upper
        if !Self.isTrackInfoRow(infoRow) {
            _ = await pressAndWaitForRedraw(.nameValue, timeout: Self.pluginEditMustReactTimeout, timing: &timing)
            infoRow = await readableInfoRow()
        }
        var stepsTaken = 0
        while let open = Self.insertNumber(inInfoRow: infoRow), open != insert + 1, stepsTaken < 2 * Self.pluginSlotCount {
            let step: MCUProtocol.ButtonFunction = open < insert + 1 ? .cursorDown : .cursorUp
            guard await pressAndWaitForRedraw(step, timeout: Self.pluginEditMayReactTimeout, timing: &timing) else { break }
            stepsTaken += 1
            infoRow = await readableInfoRow()
        }
        extras["insert_steps"] = stepsTaken
        mark("insert_reached")
        _ = await pressAndWaitForRedraw(.nameValue, timeout: Self.pluginEditMustReactTimeout, timing: &timing)
        extras["insert_info"] = infoRow.trimmingCharacters(in: .whitespaces)
        // The slot number alone does not name the strip: Plug-in Edit view has been measured
        // (2026-12-14) opening the previously selected strip's plug-in, so a write meant for the
        // Stereo Out limiter landed on TRACK04's compressor. The track name must be the one the
        // channel view showed for the requested strip.
        let openTrack = Self.trackName(inInfoRow: infoRow)
        extras["insert_track"] = openTrack
        guard let openTrack, Self.isAbbreviation(slotCell.name, of: openTrack) else {
            await leavePluginEdit(timing: &timing)
            extras["write_attempted"] = false
            return .error(HonestContract.encodeStateC(
                error: .readbackMismatch,
                hint: "Plug-in Edit view shows '\(infoRow.trimmingCharacters(in: .whitespaces))', not strip \(strip) (\(slotCell.name)); nothing was changed",
                extras: extras
            ))
        }
        guard let openSlot = Self.insertNumber(inInfoRow: infoRow), openSlot == insert + 1 else {
            await leavePluginEdit(timing: &timing)
            extras["write_attempted"] = false
            return .error(HonestContract.encodeStateC(
                error: .readbackMismatch,
                hint: "Plug-in Edit view shows '\(infoRow.trimmingCharacters(in: .whitespaces))', not insert \(insert + 1); nothing was changed",
                extras: extras
            ))
        }

        // Inspect mode: report every parameter Logic exposes and leave.
        if changes.isEmpty {
            let pages = await walkPages(lookingFor: nil, timing: &timing).pages
            extras["pages"] = Self.encode(pages)
            await leavePluginEdit(timing: &timing)
            extras["write_attempted"] = false
            Self.addTiming(&extras, started: started, timing: timing)
            return .success(HonestContract.encodeStateA(extras: extras))
        }

        var results: [[String: Any]] = []
        for change in changes {
            results.append(await apply(change, timing: &timing))
            mark("applied_\(change.param)")
        }
        await leavePluginEdit(timing: &timing)
        mark("left")
        extras["phases"] = phases
        Self.addTiming(&extras, started: started, timing: timing)

        let states = results.compactMap { $0["state"] as? String }
        extras["write_attempted"] = results.contains { ($0["write_attempted"] as? Bool) == true }
        // A single `param` keeps the flat reply shape callers already read.
        if changes.count == 1, var only = results.first {
            let state = only.removeValue(forKey: "state") as? String
            for (k, v) in only { extras[k] = v }
            switch state {
            case "A": return .success(HonestContract.encodeStateA(extras: extras))
            case "B": return .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: extras))
            default:
                let error = (only["error"] as? String).flatMap(HonestContract.FailureError.init(rawValue:)) ?? .readbackMismatch
                return .error(HonestContract.encodeStateC(error: error, hint: only["hint"] as? String, extras: extras))
            }
        }
        extras["results"] = results
        if states.allSatisfy({ $0 == "A" }) { return .success(HonestContract.encodeStateA(extras: extras)) }
        if states.contains("A") || states.contains("B") {
            return .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: extras))
        }
        return .error(HonestContract.encodeStateC(
            error: .readbackMismatch, hint: "no requested change was applied; see 'results'", extras: extras
        ))
    }

    // MARK: - One change

    private func apply(_ change: PluginEditChange, timing: inout PluginEditTiming) async -> [String: Any] {
        var out: [String: Any] = ["param": change.param]
        let walk = await walkPages(lookingFor: change.param, timing: &timing)
        guard let match = walk.match else {
            out["state"] = "C"
            out["error"] = HonestContract.FailureError.elementNotFound.rawValue
            out["write_attempted"] = false
            out["pages"] = Self.encode(walk.pages)
            if !walk.ambiguous.isEmpty { out["ambiguous_names"] = walk.ambiguous }
            out["hint"] = "no single MCU parameter cell matched '\(change.param)'; see 'pages' for the names Logic shows"
            return out
        }
        await waitForQuietDisplay(timing: &timing)
        var cell = match.cell
        let fresh = await currentCells()[cell.column]
        if fresh.name == cell.name { cell = fresh }
        out["param_name"] = cell.name
        out["param_page"] = match.page
        out["param_column"] = cell.column
        out["before_display"] = cell.display

        if let choice = change.choice {
            let outcome = await steerToChoice(column: cell.column, choice: choice)
            out["ticks_sent"] = outcome.ticks
            out["after_display"] = outcome.display
            out["write_attempted"] = outcome.ticks > 0
            out["requested_choice"] = choice
            if outcome.matched {
                out["state"] = "A"
                out["verify_source"] = "mcu_lcd_lower_row"
            } else {
                out["state"] = "B"
                out["stop_reason"] = "choice_not_found_in_either_direction"
            }
            return out
        }
        guard let target = change.value, let start = cell.value else {
            out["state"] = "C"
            out["error"] = HonestContract.FailureError.readbackUnavailable.rawValue
            out["write_attempted"] = false
            out["hint"] = "the value '\(cell.display)' shown for \(cell.name) has no number to steer toward"
            return out
        }
        let outcome = await steer(column: cell.column, from: start, to: target)
        out["ticks_sent"] = outcome.ticks
        out["after_display"] = outcome.display
        out["write_attempted"] = outcome.ticks > 0
        if let observed = outcome.value { out["observed"] = observed }
        out["requested"] = target
        let allowed = change.tolerance ?? max(abs(target) * 0.03, 0.05)
        out["tolerance"] = allowed
        if let observed = outcome.value, abs(observed - target) <= allowed {
            out["state"] = "A"
            out["verify_source"] = "mcu_lcd_lower_row"
        } else {
            out["state"] = "B"
            out["stop_reason"] = outcome.stopReason
        }
        return out
    }

    /// Rewinds to the first page (Logic reopens a plug-in where it was last left), then walks
    /// forward until the parameter is found or a page repeats. The first pass reads around the
    /// "Page n/m" overlay; only when it found nothing and the overlay hid a cell somewhere does a
    /// second pass wait the overlay out on every page.
    private func walkPages(lookingFor param: String?, timing: inout PluginEditTiming)
        async -> (pages: [[PluginEditCell]], match: (page: Int, cell: PluginEditCell)?, ambiguous: [String])
    {
        let first = await walkPagesOnce(lookingFor: param, waitForOverlay: param == nil, timing: &timing)
        guard param != nil, first.match == nil, first.sawHiddenCells else {
            return (first.pages, first.match, first.ambiguous)
        }
        let second = await walkPagesOnce(lookingFor: param, waitForOverlay: true, timing: &timing)
        return (second.pages, second.match, second.ambiguous)
    }

    private func walkPagesOnce(lookingFor param: String?, waitForOverlay: Bool, timing: inout PluginEditTiming)
        async -> (pages: [[PluginEditCell]], match: (page: Int, cell: PluginEditCell)?, ambiguous: [String], sawHiddenCells: Bool)
    {
        var sawHiddenCells = false
        // Prefer a whole-word or prefix match; fall back to Logic's consonant abbreviations
        // ("Thrs" for Threshold) only when nothing matches directly.
        func hits(in cells: [PluginEditCell], hidden: Set<Int>, for param: String) -> [PluginEditCell] {
            let visible = cells.filter { !hidden.contains($0.column) }
            let direct = visible.filter { Self.nameMatches(cell: $0.name, requested: param) }
            return direct.isEmpty ? visible.filter { Self.isAbbreviation($0.name, of: param) } : direct
        }
        // The page left by the previous change often already shows this parameter.
        if let param, !param.isEmpty, !waitForOverlay {
            let rows = await displayRows()
            let cells = Self.cells(upper: rows.upper, lower: rows.lower)
            let found = hits(in: cells, hidden: Self.overlayColumns(rows.upper), for: param)
            if found.count == 1 { return ([cells], (0, found[0]), [], false) }
        }
        // Names with the overlay-covered cells blanked, so a page compares equal to itself whether
        // or not the overlay is up.
        func visibleNames() async -> [String] {
            let rows = await displayRows()
            let hidden = Self.overlayColumns(rows.upper)
            return Self.cells(upper: rows.upper, lower: rows.lower).map { hidden.contains($0.column) ? "?" : $0.name }
        }
        for _ in 0..<Self.pluginEditMaxPages {
            let names = await visibleNames()
            guard await pressAndWaitForRedraw(.cursorLeft, timeout: Self.pluginEditMayReactTimeout, timing: &timing) else { break }
            if Self.overlayPage(await displayRows().upper) == 1 { break }
            let now = await visibleNames()
            if now == names, !now.contains("?") { break }
        }
        var pages: [[PluginEditCell]] = []
        var pageKeys: [[String]] = []
        var ambiguous: [String] = []
        for page in 0..<Self.pluginEditMaxPages {
            var key = await visibleNames()
            // When a page move scrolled by ONE parameter, the cells the overlay hides here show
            // up on the next pages, so only a full-page jump (or the first page) waits it out.
            if waitForOverlay, key.contains("?"),
               pageKeys.last.map({ !Self.scrolledByOne(from: $0, to: key) }) ?? true {
                await waitForOverlayToClear()
                key = await visibleNames()
            }
            // A page with cells still hidden cannot prove it repeats the last one: two different
            // pages can read alike once their last cells are blanked.
            if let last = pageKeys.last, last == key, !key.contains("?") { break }
            pageKeys.append(key)
            let rows = await displayRows()
            let covered = Self.overlayColumns(rows.upper)
            // Cells under the overlay hold overlay text, not names: report them blank.
            let cells = Self.cells(upper: rows.upper, lower: rows.lower).map {
                covered.contains($0.column) || $0.name == "Pa"
                    ? PluginEditCell(column: $0.column, name: "", display: $0.display) : $0
            }
            pages.append(cells)
            if let param, !param.isEmpty {
                let hidden = Self.overlayColumns(await displayRows().upper)
                if !hidden.isEmpty { sawHiddenCells = true }
                let found = hits(in: cells, hidden: hidden, for: param)
                if found.count > 1 { ambiguous = found.map(\.name) }
                if found.count == 1 { return (pages, (page, found[0]), [], sawHiddenCells) }
            }
            if !(await pressAndWaitForRedraw(.cursorRight, timeout: Self.pluginEditMayReactTimeout, timing: &timing)) { break }
        }
        // The last page's hidden cells never scroll into view; read it once the overlay is gone.
        if waitForOverlay, let last = pageKeys.last, last.contains("?") {
            await waitForOverlayToClear()
            pages[pages.count - 1] = await currentCells()
        }
        return (pages, nil, ambiguous, sawHiddenCells)
    }

    // MARK: - Steering

    /// Turns a list parameter one tick at a time until its display reads `choice`: clockwise to
    /// the end of the list, then counter-clockwise to the other end.
    private func steerToChoice(column: Int, choice: String) async -> (ticks: Int, display: String, matched: Bool) {
        var ticks = 0
        var display = await currentCells()[column].display
        if Self.displayMatches(display, choice: choice) { return (0, display, true) }
        for direction in [MCUProtocol.VPotDirection.clockwise, .counterClockwise] {
            var stalled = 0
            var lastDisplay = display
            while ticks < Self.pluginEditMaxTicks {
                let before = await cache.mcuDisplaySnapshot()
                await transport.send(MCUProtocol.encodeVPot(strip: column, direction: direction, speed: 1))
                ticks += 1
                guard await waitForLowerRedraw(after: before) else {
                    stalled += 1
                    if stalled >= 3 { break }
                    continue
                }
                display = await currentCells()[column].display
                if Self.displayMatches(display, choice: choice) { return (ticks, display, true) }
                if display == lastDisplay { stalled += 1; if stalled >= 4 { break } } else { stalled = 0 }
                lastDisplay = display
            }
        }
        return (ticks, display, false)
    }

    /// A seven-character display matches a choice when one is a prefix of the other or the
    /// display abbreviates it ("ConHal" for Concert Hall).
    static func displayMatches(_ display: String, choice: String) -> Bool {
        nameMatches(cell: display, requested: choice) || isAbbreviation(display, of: choice)
    }

    private func steer(column: Int, from start: Double, to target: Double)
        async -> (ticks: Int, value: Double?, display: String, stopReason: String)
    {
        var ticks = 0
        var current = start
        var display = ""
        var best: (distance: Double, value: Double, display: String) = (abs(start - target), start, "")
        // Coarse then fine: speed 4 until the value crosses the target, then single ticks back
        // with CMD/ALT held (Logic's fine mode) until it crosses again.
        let phases: [(speed: UInt8, fine: Bool)] = [(4, false), (1, false), (1, true)]
        for phase in phases {
            if abs(current - target) < 1e-9 { break }
            let direction: MCUProtocol.VPotDirection = target > current ? .clockwise : .counterClockwise
            if phase.fine { await transport.send(MCUProtocol.encodeButton(.cmdAlt, on: true)) }
            var stalled = 0
            while ticks < Self.pluginEditMaxTicks {
                let before = await cache.mcuDisplaySnapshot()
                await transport.send(MCUProtocol.encodeVPot(strip: column, direction: direction, speed: phase.speed))
                ticks += 1
                guard await waitForLowerRedraw(after: before) else {
                    stalled += 1
                    if stalled >= 3 { break } // the parameter is at its end of range
                    continue
                }
                let cell = await currentCells()[column]
                display = cell.display
                guard let value = cell.value else { continue }
                if value == current { stalled += 1; if stalled >= 6 { break }; continue }
                stalled = 0
                current = value
                if abs(value - target) < best.distance { best = (abs(value - target), value, display) }
                let crossed = direction == .clockwise ? value >= target : value <= target
                if crossed { break }
            }
            if phase.fine { await transport.send(MCUProtocol.encodeButton(.cmdAlt, on: false)) }
        }
        // Return to the closest value seen if the last move overshot it.
        if abs(current - target) > best.distance + 1e-9 {
            let direction: MCUProtocol.VPotDirection = best.value > current ? .clockwise : .counterClockwise
            await transport.send(MCUProtocol.encodeButton(.cmdAlt, on: true))
            for _ in 0..<50 {
                let before = await cache.mcuDisplaySnapshot()
                await transport.send(MCUProtocol.encodeVPot(strip: column, direction: direction, speed: 1))
                ticks += 1
                guard await waitForLowerRedraw(after: before) else { break }
                let cell = await currentCells()[column]
                display = cell.display
                guard let value = cell.value else { break }
                current = value
                if abs(value - best.value) < 1e-9 { break }
                let passed = direction == .clockwise ? value > best.value : value < best.value
                if passed { break }
            }
            await transport.send(MCUProtocol.encodeButton(.cmdAlt, on: false))
        }
        let reason = ticks >= Self.pluginEditMaxTicks ? "tick_budget_exhausted" : "closest_reachable_value"
        return (ticks, current, display, reason)
    }

    // MARK: - Parsing

    enum ChangesFailure: Error { case invalid(String); var message: String { if case .invalid(let m) = self { return m }; return "" } }

    /// `changes` (a JSON array of {param, value|choice, tolerance?}) or the single-change
    /// `param` + `value|choice` + `tolerance` form. No change at all is inspect mode.
    static func parseChanges(_ params: [String: String]) -> Result<[PluginEditChange], ChangesFailure> {
        if let json = params["changes"] {
            guard let data = json.data(using: .utf8),
                  let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]], !list.isEmpty else {
                return .failure(.invalid("'changes' must be a non-empty array of {param, value|choice, tolerance?}"))
            }
            if params["param"] != nil || params["value"] != nil || params["choice"] != nil {
                return .failure(.invalid("takes either 'changes' or a single 'param', not both"))
            }
            var out: [PluginEditChange] = []
            for item in list {
                guard let param = (item["param"] as? String)?.trimmingCharacters(in: .whitespaces), !param.isEmpty else {
                    return .failure(.invalid("every entry of 'changes' needs a 'param'"))
                }
                let value = (item["value"] as? NSNumber)?.doubleValue ?? (item["value"] as? String).flatMap(Double.init)
                let choice = item["choice"] as? String
                guard (value == nil) != (choice == nil) else {
                    return .failure(.invalid("entry '\(param)' needs exactly one of a numeric 'value' or a text 'choice'"))
                }
                let tolerance = (item["tolerance"] as? NSNumber)?.doubleValue
                out.append(PluginEditChange(param: param, value: value, choice: choice, tolerance: tolerance))
            }
            return .success(out)
        }
        let param = params["param"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = params["value"].flatMap(Double.init)
        if params["value"] != nil && value == nil {
            return .failure(.invalid("'value' must be a number in the unit Logic displays for the parameter"))
        }
        let choice = params["choice"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        if value != nil && choice != nil { return .failure(.invalid("takes either a numeric 'value' or a text 'choice', not both")) }
        guard value != nil || choice != nil else { return .success([]) }
        guard let param, !param.isEmpty else {
            return .failure(.invalid("needs 'param' (the parameter name as Logic shows it) together with 'value'"))
        }
        return .success([PluginEditChange(param: param, value: value, choice: choice,
                                          tolerance: params["tolerance"].flatMap(Double.init))])
    }

    // MARK: - LCD helpers

    private func currentCells() async -> [PluginEditCell] {
        let snapshot = await cache.mcuDisplaySnapshot()
        return Self.cells(upper: snapshot.upper, lower: snapshot.lower)
    }

    private func displayRows() async -> (upper: String, lower: String) {
        let snapshot = await cache.mcuDisplaySnapshot()
        return (snapshot.upper, snapshot.lower)
    }

    static func cell(_ rows: (upper: String, lower: String), _ column: Int) -> PluginEditCell {
        cells(upper: rows.upper, lower: rows.lower)[column]
    }

    static func isEmptySlot(_ display: String) -> Bool {
        display.isEmpty || display.hasPrefix("--")
    }

    static func cells(upper: String, lower: String) -> [PluginEditCell] {
        let up = Array(upper.padding(toLength: 56, withPad: " ", startingAt: 0))
        let low = Array(lower.padding(toLength: 56, withPad: " ", startingAt: 0))
        return (0..<8).map { column in
            let range = (column * pluginEditCellWidth)..<((column + 1) * pluginEditCellWidth)
            return PluginEditCell(
                column: column,
                name: String(up[range]).trimmingCharacters(in: .whitespaces),
                display: String(low[range]).trimmingCharacters(in: .whitespaces)
            )
        }
    }

    static func encode(_ pages: [[PluginEditCell]]) -> [[[String: Any]]] {
        pages.map { $0.map { ["column": $0.column, "name": $0.name, "display": $0.display] } }
    }

    /// Per-call measurements reported with every reply: how long each redraw burst lasted and
    /// how long Logic took to react to each press. The timeouts above are set against these.
    struct PluginEditTiming {
        var bursts: [Int] = []
        var reactions: [Int] = []
    }

    static func addTiming(_ extras: inout [String: Any], started: Date, timing: PluginEditTiming) {
        let bursts = timing.bursts
        extras["elapsed_ms"] = Int(Date().timeIntervalSince(started) * 1000)
        let sorted = timing.reactions.sorted()
        if !sorted.isEmpty {
            extras["reaction_ms"] = ["count": sorted.count, "p50": sorted[sorted.count / 2],
                                     "p95": sorted[min(sorted.count - 1, sorted.count * 95 / 100)], "max": sorted.last!]
        }
        if let longest = bursts.max() {
            extras["redraw_burst_ms_max"] = longest
            extras["redraw_burst_ms_p50"] = bursts.sorted()[bursts.count / 2]
        }
    }

    static func isTrackInfoRow(_ upper: String) -> Bool {
        upper.hasPrefix("Track ") && insertNumber(inInfoRow: upper) != nil
    }

    /// The 1-based slot in `Track 1 "Acoustic Guitar" Ins.7 "Channel EQ (s/s)"`. Logic spells it
    /// `Insert 7` when the names leave room, so both forms are read.
    static func insertNumber(inInfoRow upper: String) -> Int? {
        guard let range = upper.range(of: #"Ins(?:\.|ert )\d+"#, options: .regularExpression) else { return nil }
        return Int(upper[range].filter(\.isNumber))
    }

    /// The quoted track name in `Track 1 "Acoustic Guitar" Ins.7 "Channel EQ (s/s)"`.
    static func trackName(inInfoRow upper: String) -> String? {
        guard upper.hasPrefix("Track "),
              let open = upper.firstIndex(of: "\""),
              let close = upper[upper.index(after: open)...].firstIndex(of: "\"") else { return nil }
        let name = upper[upper.index(after: open)..<close]
        return name.isEmpty ? nil : String(name)
    }

    /// Logic abbreviates names to fit seven characters ("Thresh", "Rel"), so a cell matches when
    /// its letters are a prefix of the requested name or the other way round, ignoring case,
    /// spaces and punctuation.
    static func nameMatches(cell: String, requested: String) -> Bool {
        func key(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }
        let c = key(cell), r = key(requested)
        guard !c.isEmpty, !r.isEmpty else { return false }
        return c == r || r.hasPrefix(c) || c.hasPrefix(r)
    }

    /// Logic abbreviates by dropping letters ("Thrs", "DcTime", "Stroph"): every letter of the
    /// cell appears in order in the requested name, starting with the same letter.
    static func isAbbreviation(_ cell: String, of requested: String) -> Bool {
        func key(_ s: String) -> [Character] { Array(s.lowercased().filter { $0.isLetter || $0.isNumber }) }
        let c = key(cell), r = key(requested)
        guard c.count >= 2, let first = c.first, first == r.first else { return false }
        var index = r.startIndex
        for ch in c {
            guard let found = r[index...].firstIndex(of: ch) else { return false }
            index = r.index(after: found)
        }
        return true
    }

    /// First number in an MCU value display, scaled by a following k (kHz, k samples). A tempo
    /// division reads as its length in whole notes ("1/4" = 0.25, "1/8." = 0.1875,
    /// "1/8t" = 0.0833), which keeps Logic's note-value lists monotonic.
    static func parseDisplayNumber(_ display: String) -> Double? {
        let trimmed = display.trimmingCharacters(in: .whitespaces)
        if let match = trimmed.range(of: #"^\d+/\d+"#, options: .regularExpression) {
            let parts = trimmed[match].split(separator: "/").compactMap { Double($0) }
            if parts.count == 2, parts[1] != 0 {
                var length = parts[0] / parts[1]
                let suffix = trimmed[match.upperBound...].lowercased()
                if suffix.hasPrefix(".") { length *= 1.5 }
                if suffix.hasPrefix("t") { length *= 2.0 / 3.0 }
                return length
            }
        }
        let pattern = #"[-+]?\d+(?:[.,]\d+)?"#
        guard let range = display.range(of: pattern, options: .regularExpression) else { return nil }
        guard var value = Double(display[range].replacingOccurrences(of: ",", with: ".")) else { return nil }
        let rest = display[range.upperBound...].trimmingCharacters(in: .whitespaces)
        if rest.lowercased().hasPrefix("k") { value *= 1000 }
        return value
    }

    // MARK: - Waiting on the display (event-driven: StateCache resumes waiters on each write)

    /// The next LCD write after the current one, or false after `timeout` seconds.
    private func waitForWrite(timeout: Double) async -> Bool {
        let now = await cache.mcuDisplaySnapshot()
        return await cache.waitForMCUDisplayWrite(afterUpper: now.upperSequence, afterLower: now.lowerSequence,
                                                  timeout: max(timeout, 0))
    }

    private func pressAndWaitForRedraw(_ function: MCUProtocol.ButtonFunction, strip: Int = 0,
                                       timeout: Double, timing: inout PluginEditTiming) async -> Bool {
        let before = await cache.mcuDisplaySnapshot()
        let pressed = Date()
        await pressButton(function, strip: strip)
        guard await cache.waitForMCUDisplayWrite(afterUpper: before.upperSequence, afterLower: before.lowerSequence,
                                                 timeout: timeout) else { return false }
        timing.reactions.append(Int(Date().timeIntervalSince(pressed) * 1000))
        await waitForQuietDisplay(timing: &timing)
        return true
    }



    /// Waits until neither LCD row has been written for `pluginEditQuietWindow`, so a read sees
    /// one finished redraw. Records how long the burst of writes lasted, which is what the quiet
    /// window is measured against. Logic's "Page n/m" overlay is NOT waited out here: it stays
    /// about two seconds (measured 2026-12-10) and only hides the cells it covers, which
    /// `overlayColumns` reports so readers can skip them or wait only when they matter.
    private func waitForQuietDisplay(timing: inout PluginEditTiming) async {
        let started = Date()
        let deadline = started.addingTimeInterval(3.0)
        var lastWrite = started
        while Date() < deadline, await waitForWrite(timeout: Self.pluginEditQuietWindow) {
            lastWrite = Date()
        }
        timing.bursts.append(Int(lastWrite.timeIntervalSince(started) * 1000))
    }

    /// True when `next` is `previous` moved left by one cell, ignoring cells hidden ("?").
    static func scrolledByOne(from previous: [String], to next: [String]) -> Bool {
        guard previous.count == next.count, previous.count > 1 else { return false }
        var compared = 0
        for i in 0..<(next.count - 1) where next[i] != "?" && previous[i + 1] != "?" {
            if next[i] != previous[i + 1] { return false }
            compared += 1
        }
        return compared > 0
    }

    /// Waits (up to three seconds) until the "Page n/m" overlay has left the upper row.
    private func waitForOverlayToClear() async {
        let deadline = Date().addingTimeInterval(3.0)
        while !Self.overlayColumns(await displayRows().upper).isEmpty, Date() < deadline {
            _ = await waitForWrite(timeout: deadline.timeIntervalSinceNow)
        }
    }

    /// The page number in Logic's "Page n/m" overlay, when it is showing.
    static func overlayPage(_ upper: String) -> Int? {
        guard let range = upper.range(of: #"ge \d+/"#, options: .regularExpression) else { return nil }
        return Int(upper[range].filter(\.isNumber))
    }

    /// The name cells hidden by Logic's transient "Page n/m" overlay.
    static func overlayColumns(_ upper: String) -> Set<Int> {
        guard let range = upper.range(of: #"(?:Pa\s*)?ge \d+/\d+"#, options: .regularExpression) else { return [] }
        let start = upper.distance(from: upper.startIndex, to: range.lowerBound)
        let end = upper.distance(from: upper.startIndex, to: range.upperBound) - 1
        return Set((start / pluginEditCellWidth)...(end / pluginEditCellWidth))
    }

    /// The info row, once it names an insert. Logic briefly overlays the last-touched parameter's
    /// full name on the upper row (measured 2026-12-10: "Lookahead" over `Ins.10`), so a read
    /// during that overlay waits for the next redraws, up to two seconds, rather than refusing.
    private func readableInfoRow() async -> String {
        let deadline = Date().addingTimeInterval(2.0)
        var row = await displayRows().upper
        while Self.insertNumber(inInfoRow: row) == nil, Date() < deadline {
            _ = await waitForWrite(timeout: deadline.timeIntervalSinceNow)
            row = await displayRows().upper
        }
        return row
    }

    private func waitForLowerRedraw(after before: (upper: String, lower: String, upperSequence: UInt64, lowerSequence: UInt64)) async -> Bool {
        let deadline = Date().addingTimeInterval(Double(Self.pluginEditRedrawTimeoutMs) / 1000)
        var upperSeen = before.upperSequence
        while Date() < deadline {
            guard await cache.waitForMCUDisplayWrite(afterUpper: upperSeen, afterLower: before.lowerSequence,
                                                     timeout: deadline.timeIntervalSinceNow) else { return false }
            let now = await cache.mcuDisplaySnapshot()
            if now.lowerSequence != before.lowerSequence {
                // A value redraw can arrive in more than one write; take the settled row.
                _ = await cache.waitForMCUDisplayWrite(afterUpper: now.upperSequence, afterLower: now.lowerSequence,
                                                       timeout: 0.015)
                return true
            }
            upperSeen = now.upperSequence
        }
        return false
    }

    /// Back to Pan mode, which closes the plug-in window Logic opened for Plug-in Edit view.
    private func leavePluginEdit(timing: inout PluginEditTiming) async {
        _ = await pressAndWaitForRedraw(.assignPan, timeout: Self.pluginEditMayReactTimeout, timing: &timing)
    }

    private func mcuConnectionExtrasForPluginEdit() async -> [String: Any] {
        let conn = await cache.getMCUConnection()
        return ["mcu_connected": conn.isConnected, "mcu_registered_as_device": conn.registeredAsDevice]
    }
}
