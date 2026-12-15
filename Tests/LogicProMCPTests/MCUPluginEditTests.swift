import Testing
@testable import LogicProMCP

@Suite("MCU Plug-in Edit view parsing")
struct MCUPluginEditTests {
    @Test("a display value reads its first number, k-scaled, and a note value as its length")
    func parsesDisplayNumbers() {
        #expect(MCUChannel.parseDisplayNumber("-26.0 d") == -26.0)
        #expect(MCUChannel.parseDisplayNumber("3.1:1") == 3.1)
        #expect(MCUChannel.parseDisplayNumber("1.20k") == 1200)
        #expect(MCUChannel.parseDisplayNumber("1/4") == 0.25)
        #expect(MCUChannel.parseDisplayNumber("1/8.") == 0.1875)
        #expect(MCUChannel.parseDisplayNumber("Off") == nil)
    }

    @Test("Logic's abbreviations match the full parameter name")
    func matchesAbbreviations() {
        #expect(MCUChannel.nameMatches(cell: "Gain", requested: "gain"))
        #expect(MCUChannel.nameMatches(cell: "Rel", requested: "Release"))
        #expect(MCUChannel.isAbbreviation("Thrs", of: "Threshold"))
        #expect(MCUChannel.isAbbreviation("DcTime", of: "Decay Time"))
        #expect(!MCUChannel.isAbbreviation("Ratio", of: "Threshold"))
    }

    @Test("the info row names the open insert")
    func readsInsertNumber() {
        let row = #"Track 1 "Acoustic Guitar" Ins.7 "Channel EQ (s/s)" P"#
        #expect(MCUChannel.isTrackInfoRow(row))
        #expect(MCUChannel.insertNumber(inInfoRow: row) == 7)
        #expect(MCUChannel.insertNumber(inInfoRow: #"Track 1 "Gtr" Insert 6 "ChromaVerb (s/s)""#) == 6)
        #expect(MCUChannel.insertNumber(inInfoRow: "Gain   Bal") == nil)
    }

    @Test("the info row names the open track, matched against the strip's channel-view name")
    func readsTrackName() {
        let row = #"Track 2 "TRACK04"   Ins.3 "Compressor (m/m)"   Page 1/3"#
        #expect(MCUChannel.trackName(inInfoRow: row) == "TRACK04")
        #expect(MCUChannel.trackName(inInfoRow: "Gain   Bal") == nil)
        // Measured 2026-12-14: strip 2 requested, TRACK04's insert open.
        #expect(!MCUChannel.isAbbreviation("St Out", of: "TRACK04"))
        #expect(!MCUChannel.isAbbreviation("TRAC03", of: "TRACK04"))
        #expect(MCUChannel.isAbbreviation("St Out", of: "Stereo Out"))
        #expect(MCUChannel.isAbbreviation("TRAC04", of: "TRACK04"))
    }

    @Test("cells split the 56-character rows into eight 7-character columns")
    func splitsCells() {
        let cells = MCUChannel.cells(upper: "Gain   Bal    ", lower: "0.0 dB 0.0 %  ")
        #expect(cells.count == 8)
        #expect(cells[0].name == "Gain" && cells[0].display == "0.0 dB")
        #expect(cells[1].name == "Bal" && cells[1].value == 0)
    }

    @Test("the Page n/m overlay hides the cells it covers and names its page")
    func readsOverlay() {
        let upper = "Thrs   Ratio  Attack Rel    AutRel MakeUpPage 2/3"
        #expect(MCUChannel.overlayColumns(upper) == [5, 6])
        #expect(MCUChannel.overlayPage(upper) == 2)
        // Logic sometimes leaves only the tail of the overlay on the row.
        #expect(MCUChannel.overlayColumns("Dry    Wet    RooTyp DcTime DTiSyn Freeze ge 6/9 ") == [6])
        #expect(MCUChannel.overlayColumns("Dry    Wet    RooTyp DcTime").isEmpty)
    }

    @Test("a one-parameter scroll is told from a full-page jump, ignoring hidden cells")
    func detectsOneStepScroll() {
        let page = ["Dry", "Wet", "Room", "Decay", "Sync", "Freeze", "?", "?"]
        #expect(MCUChannel.scrolledByOne(from: page, to: ["Wet", "Room", "Decay", "Sync", "Freeze", "?", "?", "?"]))
        #expect(!MCUChannel.scrolledByOne(from: page, to: ["Knee", "Peak", "LimOn", "LimThr", "Dist", "Mix", "?", "?"]))
        #expect(!MCUChannel.scrolledByOne(from: ["?", "?"], to: ["?", "?"]))
    }

    @Test("changes parse as a batch, a single param, or inspect mode")
    func parsesChanges() throws {
        let batch = try MCUChannel.parseChanges([
            "changes": #"[{"param":"Ratio","value":4},{"param":"Room Type","choice":"Hall","tolerance":0}]"#,
        ]).get()
        #expect(batch.count == 2)
        #expect(batch[0].param == "Ratio" && batch[0].value == 4 && batch[0].choice == nil)
        #expect(batch[1].choice == "Hall" && batch[1].value == nil)

        let single = try MCUChannel.parseChanges(["param": "Gain", "value": "1.5", "tolerance": "0.1"]).get()
        #expect(single.count == 1 && single[0].value == 1.5 && single[0].tolerance == 0.1)

        #expect(try MCUChannel.parseChanges([:]).get().isEmpty)

        // Refusals: both forms at once, an entry with both or neither value kind, a bad number.
        for bad: [String: String] in [
            ["changes": #"[{"param":"Ratio","value":4}]"#, "param": "Gain", "value": "1"],
            ["changes": #"[{"param":"Ratio","value":4,"choice":"x"}]"#],
            ["changes": #"[{"param":"Ratio"}]"#],
            ["changes": "[]"],
            ["param": "Gain", "value": "loud"],
            ["value": "1"],
        ] {
            if case .success = MCUChannel.parseChanges(bad) { Issue.record("accepted \(bad)") }
        }
    }

    @Test("one LCD write past the upper row lands on the lower row")
    func spillsLongUpperWriteIntoLowerRow() async {
        let cache = StateCache()
        let before = await cache.mcuDisplaySnapshot()
        let upper = "Gain   Bal".padding(toLength: 56, withPad: " ", startingAt: 0)
        await cache.updateMCUDisplayRow(upper: true, text: upper + "0.0 dB", offset: 0)
        let after = await cache.mcuDisplaySnapshot()
        #expect(after.upper.hasPrefix("Gain   Bal"))
        #expect(after.lower.hasPrefix("0.0 dB"))
        #expect(after.lowerSequence == before.lowerSequence + 1)
    }
}
