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

    @Test("cells split the 56-character rows into eight 7-character columns")
    func splitsCells() {
        let cells = MCUChannel.cells(upper: "Gain   Bal    ", lower: "0.0 dB 0.0 %  ")
        #expect(cells.count == 8)
        #expect(cells[0].name == "Gain" && cells[0].display == "0.0 dB")
        #expect(cells[1].name == "Bal" && cells[1].value == 0)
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
