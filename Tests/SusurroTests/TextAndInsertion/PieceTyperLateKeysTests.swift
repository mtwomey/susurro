import Foundation
import Testing
@testable import SusurroCore

// BEA-951 / GitHub #35: the caret may only be moved when the field's text
// proves the piece landed.

/// A plain text field that processes each keystroke event `delay` µs after it
/// was posted (a busy or slow Mac). Order is kept, as in a real event queue.
@MainActor
final class LateKeysField: PieceSink {
    var text: [UInt16]
    var caretPos = 0
    var now: UInt64 = 0
    let delay: UInt64
    var queue: [(at: UInt64, units: [UInt16])] = []
    var moves = 0

    init(_ initial: String, delay: UInt64) { text = Array(initial.utf16); self.delay = delay }

    private func tick() {
        while let k = queue.first, now >= k.at {
            text.insert(contentsOf: k.units, at: caretPos); caretPos += k.units.count
            queue.removeFirst()
        }
    }
    func post(_ piece: TypingPiece) -> Bool {
        switch piece {
        case .text(let s): queue.append((now + delay, Array(s.utf16)))
        case .newline: queue.append((now + delay, [10]))
        }
        tick()
        return true
    }
    func caret() -> Int? { tick(); return caretPos }
    func setCaret(_ offset: Int) -> Bool {
        tick(); moves += 1
        guard offset <= text.count else { return false }
        caretPos = offset
        return true
    }
    func text(in range: Range<Int>) -> String? {
        tick()
        return range.upperBound <= text.count ? String(decoding: text[range], as: UTF16.self) : nil
    }
    func length() -> Int? { tick(); return text.count }
    func pause(_ microseconds: UInt32) { now += UInt64(microseconds); tick() }

    func drain() { now += delay + 1; tick() }
    /// Put the caret at the start of 1-based `line`, as the user would.
    func click(line: Int) {
        var start = 0
        for _ in 1..<line { start = text[start...].firstIndex(of: 10)! + 1 }
        caretPos = start
    }
    var string: String { String(decoding: text, as: UTF16.self) }
}

/// Obsidian Live Preview with the caret at a heading: the caret read before
/// typing is `skew` units off from the offsets the field reports once the line
/// is no longer a heading.
@MainActor
final class SkewedOffsetsField: PieceSink {
    var text: [UInt16]
    var caretPos: Int
    let skew: Int
    var typed = false
    var moves = 0

    init(_ initial: String, caret: Int, skew: Int) { text = Array(initial.utf16); caretPos = caret; self.skew = skew }
    func post(_ piece: TypingPiece) -> Bool {
        let units: [UInt16]
        switch piece {
        case .text(let s): units = Array(s.utf16)
        case .newline: units = [10]
        }
        text.insert(contentsOf: units, at: caretPos); caretPos += units.count; typed = true
        return true
    }
    func caret() -> Int? { typed ? caretPos : caretPos + skew }
    func setCaret(_ offset: Int) -> Bool { moves += 1; caretPos = min(offset, text.count); return true }
    func text(in range: Range<Int>) -> String? {
        range.lowerBound >= 0 && range.upperBound <= text.count ? String(decoding: text[range], as: UTF16.self) : nil
    }
    func length() -> Int? { text.count }
    func pause(_ microseconds: UInt32) {}
    var string: String { String(decoding: text, as: UTF16.self) }
}

@MainActor
@Suite struct PieceTyperLateKeysTests {
    nonisolated static let delays: [UInt64] = [0, 5_000, 30_000, 80_000, 150_000, 250_000, 400_000, 1_000_000]

    /// Kyle's file, lines and phrases, in his order.
    @Test(arguments: delays) func kylesSequenceLandsOnTheRightLines(_ delay: UInt64) {
        let field = LateKeysField("\n\n# One (line 3)\n\n## One H2 (line 5)\n\n## # Line 4One H3 (line 7)\n\n\n\n# Two (line 10)",
                                  delay: delay)
        for (line, phrase) in [(4, "Line 4 Test Test Test"), (6, "Line 6, test test test test."),
                               (1, "Line 1. Test, test, test, test."), (8, "Line 8. Test, test, test, test.")] {
            field.click(line: line)
            let report = PieceTyper.type(phrase, into: field)
            #expect(report.ok)
            field.drain()
        }
        #expect(field.string == "Line 1. Test, test, test, test.\n\n# One (line 3)\nLine 4 Test Test Test\n## One H2 (line 5)\n"
                + "Line 6, test test test test.\n## # Line 4One H3 (line 7)\nLine 8. Test, test, test, test.\n\n\n# Two (line 10)")
        #expect(field.moves == 0)
    }

    /// The next chunk starts while the previous one is still in the queue.
    @Test(arguments: delays) func backToBackChunksStayInOrder(_ delay: UInt64) {
        let field = LateKeysField("\nexisting text on the next line\n", delay: delay)
        let chunks = ["Test, test, test, test, test.", " Test, test, test, test, test.", "\nA new line, then more words."]
        for c in chunks { _ = PieceTyper.type(c, into: field) }
        field.drain()
        #expect(field.string == chunks.joined() + "\nexisting text on the next line\n")
        #expect(field.moves == 0)
    }

    /// The same words already follow the caret, so the text at the target
    /// matches before anything has landed.
    @Test(arguments: delays) func identicalTextAfterTheCaretIsNotProof(_ delay: UInt64) {
        let phrase = "Test, test, test, test, test."
        let field = LateKeysField(phrase + " end", delay: delay)
        _ = PieceTyper.type(phrase + "!", into: field)
        field.drain()
        #expect(field.string == phrase + "!" + phrase + " end")
        #expect(field.moves == 0)
    }

    @Test func aLongChunkIntoASlowFieldDoesNotWaitPerPiece() {
        let field = LateKeysField("", delay: 400_000)
        let report = PieceTyper.type(String(repeating: "word ", count: 100), into: field)
        #expect(report.late == 1)
        #expect(field.now < 1_200_000, "\(field.now) µs")
    }

    @Test(arguments: [2, 3, -2, 12]) func mismatchedOffsetsNeverMoveTheCaret(_ skew: Int) {
        let field = SkewedOffsetsField("intro line text\n\n## One H2 (line 5)\nafter", caret: 17, skew: skew)
        let report = PieceTyper.type("Test, test, test, test, line 5.", into: field)
        #expect(field.string == "intro line text\n\nTest, test, test, test, line 5.## One H2 (line 5)\nafter")
        #expect(field.moves == 0 && report.restored == 0 && report.unresolved == 1)
    }

    /// A caret that jumps back is still repaired in front of existing text
    /// (BEA-914), including text the web area returns with no-break spaces.
    @Test func provedJumpIsStillRepaired() {
        final class NBSPField: StaleCaretField {
            override func text(in range: Range<Int>) -> String? {
                super.text(in: range)?.replacingOccurrences(of: " ", with: "\u{00A0}")
            }
        }
        for field in [StaleCaretField(renderDelay: 30_000), NBSPField(renderDelay: 30_000)] {
            field.text = Array(" tail".utf16)
            let report = PieceTyper.type("one two three four five six seven eight nine ten.", into: field)
            #expect(field.string == "one two three four five six seven eight nine ten. tail")
            #expect(report.restored > 0 && report.unresolved == 0 && report.late == 0)
        }
    }

    /// No readable text means no proof, so no move.
    @Test func unreadableTextNeverMovesTheCaret() {
        let field = StuckCaretField()
        _ = PieceTyper.type("some words that need several pieces to type.", into: field)
        #expect(field.moves == 0)
    }

    /// Caret readable but stuck; relies on the protocol's nil text defaults.
    @MainActor final class StuckCaretField: PieceSink {
        var moves = 0
        func post(_ piece: TypingPiece) -> Bool { true }
        func caret() -> Int? { 0 }
        func setCaret(_ offset: Int) -> Bool { moves += 1; return true }
        func pause(_ microseconds: UInt32) {}
    }
}
