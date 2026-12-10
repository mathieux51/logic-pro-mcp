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
/// 0-14): Plug-in Channel view shows one slot across the eight strips, Cursor Up/Down picks the
/// slot and the strip's V-Pot push opens it. Readback is the LCD lower row: a tick only counts
/// once Logic redraws that row, and the result is State A only when the displayed value lands
/// within tolerance of the request.
extension MCUChannel {
    /// One parameter cell of the 56-character LCD: 8 cells of 7 characters.
    struct PluginEditCell: Sendable {
        let column: Int
        let name: String
        let display: String

        var value: Double? { MCUChannel.parseDisplayNumber(display) }
    }

    static let pluginEditCellWidth = 7
    static let pluginSlotCount = 15
    /// Measured 2026-12-10 (Logic 13.0): Cursor Right scrolls Plug-in Edit view by ONE parameter,
    /// so reaching a plug-in's last parameter can take as many presses as it has parameters.
    static let pluginEditMaxPages = 48
    static let pluginEditMaxTicks = 600
    static let pluginEditRedrawTimeoutMs = 400

    func executeMCUPluginParam(_ params: [String: String]) async -> ChannelResult {
        let operation = "mixer.mcu_plugin_param"
        guard let insertText = params["insert"], let insert = Int(insertText), (0..<Self.pluginSlotCount).contains(insert) else {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "\(operation) requires 'insert' as an Int in 0...14 (the insert slot, 0 = first)",
                extras: ["operation": operation, "channel": "MCU", "write_attempted": false]
            ))
        }
        let paramName = params["param"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = params["value"].flatMap(Double.init)
        if params["value"] != nil && target == nil {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "\(operation) 'value' must be a number in the unit Logic displays for the parameter",
                extras: ["operation": operation, "channel": "MCU", "write_attempted": false]
            ))
        }
        let choice = params["choice"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        if target != nil && choice != nil {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "\(operation) takes either a numeric 'value' or a text 'choice', not both",
                extras: ["operation": operation, "channel": "MCU", "write_attempted": false]
            ))
        }
        if (target != nil || choice != nil) && (paramName ?? "").isEmpty {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "\(operation) needs 'param' (the parameter name as Logic shows it) together with 'value'",
                extras: ["operation": operation, "channel": "MCU", "write_attempted": false]
            ))
        }
        let tolerance = params["tolerance"].flatMap(Double.init)
        let stripParam = params["strip"].flatMap(Int.init)
        let strip = stripParam ?? 0
        if !(0...7).contains(strip) {
            return .error(HonestContract.encodeStateC(
                error: .invalidParams,
                hint: "\(operation) 'strip' must be 0...7 (the strip in the current MCU bank)",
                extras: ["operation": operation, "channel": "MCU", "write_attempted": false]
            ))
        }

        var extras: [String: Any] = ["operation": operation, "channel": "MCU", "insert": insert]

        // Select the channel strip with the MCU's own Select button, so the edit cannot land on
        // whichever strip Logic happened to have selected.
        extras["strip"] = strip
        if stripParam != nil {
            await pressButton(.select, strip: strip)
            await waitForQuietDisplay()
        }

        // Start from Pan mode whatever an earlier call or a person left the surface in: pressing
        // Plug-in while already in Plug-in Edit view does not return to Plug-in Channel view.
        await leavePluginEdit()
        await waitForQuietDisplay()

        // Enter Plug-in Channel view, then open the insert in Plug-in Edit view.
        guard await pressAndWaitForRedraw(.assignPlugin) else {
            for (k, v) in await mcuConnectionExtrasForPluginEdit() { extras[k] = v }
            extras["write_attempted"] = false
            return .error(HonestContract.encodeStateC(
                error: .readbackUnavailable,
                hint: "Logic did not redraw the MCU LCD after the Plug-in assignment button. Run logic_system.setup_control_surface and make sure Logic's Mackie Control surface is bound to this server.",
                extras: extras
            ))
        }
        // Plug-in Channel view shows ONE insert slot across the eight strips (upper row: track
        // names, lower row: the plug-in in that slot). Cursor Up/Down changes the slot and the
        // V-Pot push of a strip opens that strip's plug-in. Rewind to slot 1 (Up stops there),
        // then step down to the requested slot.
        for _ in 0..<Self.pluginSlotCount {
            await pressButton(.cursorUp)
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        await waitForQuietDisplay()
        for _ in 0..<insert {
            _ = await pressAndWaitForRedraw(.cursorDown)
        }
        // A Cursor Down Logic redrew late can leave the view a slot past the target, possibly on
        // an empty one. Back up to the nearest occupied slot; the Ins.N check in Plug-in Edit
        // view then steps to the exact insert.
        func slotPlugin() async -> String {
            let rows = await displayRows()
            return Self.cells(upper: rows["upper"] ?? "", lower: rows["lower"] ?? "")[strip].display
        }
        for _ in 0..<3 {
            let shown = await slotPlugin()
            guard shown.isEmpty || shown.hasPrefix("--") else { break }
            _ = await pressAndWaitForRedraw(.cursorUp)
        }
        let channelView = await displayRows()
        extras["channel_view"] = channelView
        let slotCell = Self.cells(upper: channelView["upper"] ?? "", lower: channelView["lower"] ?? "")[strip]
        extras["slot_plugin"] = slotCell.display
        if slotCell.display.isEmpty || slotCell.display.hasPrefix("--") {
            await leavePluginEdit()
            extras["write_attempted"] = false
            return .error(HonestContract.encodeStateC(
                error: .elementNotFound,
                hint: "insert \(insert) on strip \(strip) (\(slotCell.name)) is empty in Plug-in Channel view",
                extras: extras
            ))
        }
        guard await pressAndWaitForRedraw(.vpotSelect, strip: strip) else {
            await leavePluginEdit()
            extras["write_attempted"] = false
            return .error(HonestContract.encodeStateC(
                error: .readbackUnavailable,
                hint: "Logic did not redraw the MCU LCD after opening insert \(insert). The slot may be empty or no channel strip is selected.",
                extras: extras
            ))
        }

        // Logic redraws the names first and the values a moment later; a read in between pairs
        // new names with the channel view's values. Wait for the values row to leave that view.
        let valuesDeadline = Date().addingTimeInterval(2.0)
        while Date() < valuesDeadline, (await displayRows())["lower"] == channelView["lower"] {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        await waitForQuietDisplay()

        // NAME/VALUE is a latched toggle: in its other state the upper row shows
        // `Track n "name" Ins.n "plugin"` and the lower row the parameter names. Flip it back so
        // names sit over values.
        //
        // That other state is also the only place the LCD names the open insert, so it doubles
        // as the identity check: two slots holding the same plug-in look identical otherwise
        // (measured 2026-12-10, a missed Cursor Down put a write on the wrong Channel EQ).
        // In Plug-in Edit view Cursor Up/Down moves to the previous/next insert, so a slot that
        // came out wrong (a Cursor Down Logic did not act on) is corrected here, by the number
        // Logic itself shows, before anything is written.
        var infoRow = (await displayRows())["upper"] ?? ""
        if !Self.isTrackInfoRow(infoRow) {
            _ = await pressAndWaitForRedraw(.nameValue)
            infoRow = await readableInfoRow()
        }
        for _ in 0..<4 {
            guard let open = Self.insertNumber(inInfoRow: infoRow), open != insert + 1 else { break }
            let step: MCUProtocol.ButtonFunction = open < insert + 1 ? .cursorDown : .cursorUp
            for _ in 0..<abs(insert + 1 - open) { _ = await pressAndWaitForRedraw(step) }
            infoRow = await readableInfoRow()
            extras["insert_corrected"] = true
        }
        _ = await pressAndWaitForRedraw(.nameValue)
        extras["insert_info"] = infoRow.trimmingCharacters(in: .whitespaces)
        guard let openSlot = Self.insertNumber(inInfoRow: infoRow), openSlot == insert + 1 else {
            await leavePluginEdit()
            extras["write_attempted"] = false
            return .error(HonestContract.encodeStateC(
                error: .readbackMismatch,
                hint: "Plug-in Edit view opened '\(infoRow.trimmingCharacters(in: .whitespaces))', not insert \(insert + 1); nothing was changed",
                extras: extras
            ))
        }

        // Logic reopens a plug-in on the page it was last left on; rewind to page one.
        for _ in 0..<Self.pluginEditMaxPages {
            let names = await currentCells().map(\.name)
            guard await pressAndWaitForRedraw(.cursorLeft) else { break }
            if await currentCells().map(\.name) == names { break }
        }

        // Walk the pages, collecting cells until a page repeats.
        var pages: [[PluginEditCell]] = []
        var match: (page: Int, cell: PluginEditCell)?
        var ambiguous: [String] = []
        for page in 0..<Self.pluginEditMaxPages {
            let cells = await currentCells()
            if let last = pages.last, last.map(\.name) == cells.map(\.name) { break }
            pages.append(cells)
            if let paramName, !paramName.isEmpty {
                // Prefer a whole-word or prefix match; fall back to Logic's consonant
                // abbreviations ("Thrs" for Threshold) only when nothing matches directly.
                var hits = cells.filter { Self.nameMatches(cell: $0.name, requested: paramName) }
                if hits.isEmpty { hits = cells.filter { Self.isAbbreviation($0.name, of: paramName) } }
                if hits.count > 1 { ambiguous = hits.map(\.name) }
                if hits.count == 1 && match == nil { match = (page, hits[0]) }
                if match != nil { break }
            }
            if !(await pressAndWaitForRedraw(.cursorRight)) { break }
        }
        extras["pages"] = pages.map { $0.map { ["column": $0.column, "name": $0.name, "display": $0.display] } }

        // Inspect mode: no value requested, report what Logic exposes and leave.
        if target == nil && choice == nil {
            await leavePluginEdit()
            extras["write_attempted"] = false
            return .success(HonestContract.encodeStateA(extras: extras))
        }
        guard var match else {
            await leavePluginEdit()
            extras["write_attempted"] = false
            if !ambiguous.isEmpty { extras["ambiguous_names"] = ambiguous }
            return .error(HonestContract.encodeStateC(
                error: .elementNotFound,
                hint: "no single MCU parameter cell matched '\(paramName ?? "")' on insert \(insert); see 'pages' for the names Logic shows",
                extras: extras
            ))
        }
        extras["param_name"] = match.cell.name
        extras["param_page"] = match.page
        extras["param_column"] = match.cell.column
        extras["before_display"] = match.cell.display

        await waitForQuietDisplay()
        let fresh = await currentCells()[match.cell.column]
        if fresh.name == match.cell.name { match = (match.page, fresh); extras["before_display"] = fresh.display }

        if let choice {
            let outcome = await steerToChoice(column: match.cell.column, choice: choice)
            extras["ticks_sent"] = outcome.ticks
            extras["after_display"] = outcome.display
            extras["write_attempted"] = outcome.ticks > 0
            extras["requested_choice"] = choice
            await leavePluginEdit()
            if outcome.matched {
                extras["verify_source"] = "mcu_lcd_lower_row"
                return .success(HonestContract.encodeStateA(extras: extras))
            }
            extras["stop_reason"] = "choice_not_found_in_either_direction"
            return .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: extras))
        }
        guard let target else { return .error("unreachable: no value and no choice") }
        guard let start = match.cell.value else {
            await leavePluginEdit()
            extras["write_attempted"] = false
            return .error(HonestContract.encodeStateC(
                error: .readbackUnavailable,
                hint: "the value '\(match.cell.display)' shown for \(match.cell.name) has no number to steer toward",
                extras: extras
            ))
        }

        let column = match.cell.column
        let outcome = await steer(column: column, from: start, to: target)
        extras["ticks_sent"] = outcome.ticks
        extras["after_display"] = outcome.display
        extras["write_attempted"] = outcome.ticks > 0
        if let observed = outcome.value { extras["observed"] = observed }
        extras["requested"] = target
        await leavePluginEdit()

        let allowed = tolerance ?? max(abs(target) * 0.03, 0.05)
        extras["tolerance"] = allowed
        if let observed = outcome.value, abs(observed - target) <= allowed {
            extras["verify_source"] = "mcu_lcd_lower_row"
            return .success(HonestContract.encodeStateA(extras: extras))
        }
        extras["stop_reason"] = outcome.stopReason
        return .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: extras))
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
                guard await waitForLowerRedraw(after: before.lowerSequence) else {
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
                guard await waitForLowerRedraw(after: before.lowerSequence) else {
                    stalled += 1
                    if stalled >= 3 { break } // the parameter is at its end of range
                    continue
                }
                let cell = Self.cells(upper: (await cache.mcuDisplaySnapshot()).upper,
                                      lower: (await cache.mcuDisplaySnapshot()).lower)[column]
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
                guard await waitForLowerRedraw(after: before.lowerSequence) else { break }
                let cell = Self.cells(upper: (await cache.mcuDisplaySnapshot()).upper,
                                      lower: (await cache.mcuDisplaySnapshot()).lower)[column]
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

    // MARK: - LCD helpers

    private func currentCells() async -> [PluginEditCell] {
        let snapshot = await cache.mcuDisplaySnapshot()
        return Self.cells(upper: snapshot.upper, lower: snapshot.lower)
    }

    private func displayRows() async -> [String: String] {
        let snapshot = await cache.mcuDisplaySnapshot()
        return ["upper": snapshot.upper, "lower": snapshot.lower]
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

    static func isTrackInfoRow(_ upper: String) -> Bool {
        upper.hasPrefix("Track ") && insertNumber(inInfoRow: upper) != nil
    }

    /// The 1-based slot in `Track 1 "Acoustic Guitar" Ins.7 "Channel EQ (s/s)"`. Logic spells it
    /// `Insert 7` when the names leave room, so both forms are read.
    static func insertNumber(inInfoRow upper: String) -> Int? {
        guard let range = upper.range(of: #"Ins(?:\.|ert )\d+"#, options: .regularExpression) else { return nil }
        return Int(upper[range].filter(\.isNumber))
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

    // MARK: - Buttons with redraw confirmation

    private func pressAndWaitForRedraw(_ function: MCUProtocol.ButtonFunction, strip: Int = 0) async -> Bool {
        let before = await cache.mcuDisplaySnapshot()
        await pressButton(function, strip: strip)
        let deadline = Date().addingTimeInterval(1.5)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
            let now = await cache.mcuDisplaySnapshot()
            if now.upperSequence != before.upperSequence || now.lowerSequence != before.lowerSequence {
                await waitForQuietDisplay()
                return true
            }
        }
        return false
    }

    /// Waits until neither LCD row has been written for 250 ms, and until Logic's transient
    /// "Page n/m" overlay is gone, so a read sees one finished redraw.
    private func waitForQuietDisplay() async {
        let deadline = Date().addingTimeInterval(3.0)
        var last = await cache.mcuDisplaySnapshot()
        var quietSince = Date()
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 25_000_000)
            let now = await cache.mcuDisplaySnapshot()
            if now.upperSequence != last.upperSequence || now.lowerSequence != last.lowerSequence {
                last = now
                quietSince = Date()
                continue
            }
            let overlay = now.upper.range(of: #"Pa\s*ge \d+/\d+"#, options: .regularExpression) != nil
            if Date().timeIntervalSince(quietSince) >= 0.25 && !overlay { return }
        }
    }

    /// The info row, once it names an insert. Logic briefly overlays the last-touched parameter's
    /// full name on the upper row (measured 2026-12-10: "Lookahead" over `Ins.10`), so a read
    /// during that overlay is retried for up to two seconds rather than refused.
    private func readableInfoRow() async -> String {
        var row = (await displayRows())["upper"] ?? ""
        for _ in 0..<8 where Self.insertNumber(inInfoRow: row) == nil {
            try? await Task.sleep(nanoseconds: 250_000_000)
            row = (await displayRows())["upper"] ?? ""
        }
        return row
    }

    private func waitForLowerRedraw(after sequence: UInt64) async -> Bool {
        let deadline = Date().addingTimeInterval(Double(Self.pluginEditRedrawTimeoutMs) / 1000)
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
            if await cache.mcuDisplaySnapshot().lowerSequence != sequence {
                try? await Task.sleep(nanoseconds: 15_000_000)
                return true
            }
        }
        return false
    }

    /// Back to Pan mode, which closes the plug-in window Logic opened for Plug-in Edit view.
    private func leavePluginEdit() async {
        await pressButton(.assignPan)
        try? await Task.sleep(nanoseconds: 100_000_000)
    }

    private func mcuConnectionExtrasForPluginEdit() async -> [String: Any] {
        let conn = await cache.getMCUConnection()
        return ["mcu_connected": conn.isConnected, "mcu_registered_as_device": conn.registeredAsDevice]
    }
}
