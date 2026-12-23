import Foundation
import Testing
@testable import SusurroCore

/// A text area that re-renders asynchronously (BEA-914 model of Ardia's
/// React chat input): a keystroke inserts at the caret right away, but the
/// first keystroke after a render schedules a render `renderDelay` µs later
/// that restores the selection captured at that first keystroke. Keystrokes
/// that arrive before the render fires are clobbered back to the stale caret.
@MainActor
class StaleCaretField: PieceSink {
    var text: [UInt16] = []
    var caretPos = 0
    var now: UInt64 = 0
    let renderDelay: UInt64
    var pendingRender: (fireAt: UInt64, caret: Int)?
    var caretReadable = true

    init(renderDelay: UInt64) { self.renderDelay = renderDelay }

    private func tick() {
        if let r = pendingRender, now >= r.fireAt { caretPos = r.caret; pendingRender = nil }
    }
    func post(_ piece: TypingPiece) -> Bool {
        tick()
        let units: [UInt16]
        switch piece {
        case .text(let s): units = Array(s.utf16)
        case .newline: units = [10]
        }
        text.insert(contentsOf: units, at: caretPos)
        caretPos += units.count
        if pendingRender == nil { pendingRender = (now + renderDelay, caretPos) }
        return true
    }
    func caret() -> Int? { tick(); return caretReadable ? caretPos : nil }
    func setCaret(_ offset: Int) -> Bool { tick(); caretPos = offset; return true }
    func text(in range: Range<Int>) -> String? {
        tick()
        return range.upperBound <= text.count ? String(decoding: text[range], as: UTF16.self) : nil
    }
    func length() -> Int? { tick(); return text.count }
    func pause(_ microseconds: UInt32) { now += UInt64(microseconds); tick() }
    var string: String { String(decoding: text, as: UTF16.self) }
}

@MainActor
@Suite struct PieceTyperTests {
    // The 2026-12-09 specimen's chunk 2 (62 UTF-16 units, 4 pieces).
    nonisolated static let chunk = " but occasionally, when I'm speaking for long periods of time."
    nonisolated static let longLine = "z019 main g300 the quick brown fox jumps over the lazy dog again and again"

    /// How the specimen was split before BEA-920 (pieces start with spaces).
    let specimenPieces: [TypingPiece] = [.text(" but occasionally,"), .text(" when I'm speaking"),
                                         .text(" for long periods "), .text("of time.")]

    @Test func splitsLikeTheSpecimen() {
        // BEA-920: a leading space travels as its own one-character piece.
        #expect(PieceTyper.pieces(Self.chunk) == [.text(" "), .text("but occasionally, "), .text("when I'm speaking "),
                                             .text("for long periods o"), .text("f time.")])
        #expect(PieceTyper.pieces("ab\ncd") == [.text("ab"), .newline, .text("cd")])
        #expect(PieceTyper.pieces("") == [])
        // Never splits a grapheme: 👍🏽 is 4 UTF-16 units.
        let p = PieceTyper.pieces(String(repeating: "x", count: 16) + "👍🏽")
        #expect(p == [.text(String(repeating: "x", count: 16)), .text("👍🏽")])
    }

    /// The old fixed 2 ms pacing reproduces the specimen's p1 p4 p2 p3 order.
    @Test func naivePacingReproducesTheJumble() {
        let field = StaleCaretField(renderDelay: 5_000)
        for piece in specimenPieces { _ = field.post(piece); field.pause(2_000) }
        #expect(field.string == " but occasionally,of time. when I'm speaking for long periods ")
    }

    @Test(arguments: [0, 1_000, 3_000, 7_000, 15_000] as [UInt64])
    func pacedTypingKeepsOrderAcrossRenderDelays(_ delay: UInt64) {
        let field = StaleCaretField(renderDelay: delay)
        field.text = Array("prefix".utf16); field.caretPos = 6
        var long = ""
        for i in 0..<20 { long += " sentence number \(i) of a long hands-free session." }
        let report = PieceTyper.type(long, into: field)
        #expect(field.string == "prefix" + long)
        #expect(report.unresolved == 0 && report.ok)
    }

    @Test func restoresACaretThatJumpsBack() {
        // A render slower than the dwell: the caret is put back explicitly.
        let field = StaleCaretField(renderDelay: 30_000)
        let report = PieceTyper.type(Self.chunk, into: field)
        #expect(field.string == Self.chunk)
        #expect(report.unresolved == 0)
    }

    @Test func unreadableCaretFallsBackToBlindPacing() {
        let field = StaleCaretField(renderDelay: 0)
        field.caretReadable = false
        let report = PieceTyper.type(Self.chunk, into: field)
        #expect(field.string == Self.chunk)
        #expect(report.blind == 5 && report.verified == 0)
    }

    /// BEA-920 model of Herdr: a multi-character event whose text starts
    /// with a space is dropped whole; everything else arrives.
    @MainActor final class HerdrLikeField: PieceSink {
        var text = ""
        func post(_ piece: TypingPiece) -> Bool {
            switch piece {
            case .text(let s): if !(s.utf16.count > 1 && s.first?.isWhitespace == true) { text += s }
            case .newline: text += "\n"
            }
            return true
        }
        func caret() -> Int? { nil }
        func setCaret(_ offset: Int) -> Bool { false }
        func pause(_ microseconds: UInt32) {}
    }

    @Test(arguments: [chunk, " short", "  two leading", longLine, "a\n b\n\tc", String(repeating: "word ", count: 40),
                      " 👍🏽 ok", "trailing space "])
    func noMultiCharacterPieceStartsWithWhitespace(_ s: String) {
        let p = PieceTyper.pieces(s)
        for case .text(let t) in p {
            #expect(!(t.utf16.count > 1 && t.first!.isWhitespace), "piece \(t.debugDescription)")
            #expect(t.utf16.count <= PieceTyper.maxPieceUTF16)
        }
        let joined = p.map { if case .text(let t) = $0 { return t } else { return "\n" } }.joined()
        #expect(joined == s)
    }

    @Test(arguments: [" short dictation", chunk, longLine])
    func herdrLikeFieldReceivesEverything(_ s: String) {
        let field = HerdrLikeField()
        _ = PieceTyper.type(s, into: field)
        #expect(field.text == s)
        // Before BEA-920 the same field lost the space-led pieces.
        let old = HerdrLikeField()
        for piece in specimenPieces { _ = old.post(piece) }
        #expect(old.text == "of time.")
    }

    /// A piece whose keystrokes can't be built: the report says so and the
    /// rest of the chunk is typed blind (its caret offset is unknown now).
    @MainActor final class FailingPostField: PieceSink {
        var text = ""
        var posts = 0
        let failAt: Int
        init(failAt: Int) { self.failAt = failAt }
        func post(_ piece: TypingPiece) -> Bool {
            defer { posts += 1 }
            if posts == failAt { return false }
            switch piece {
            case .text(let s): text += s
            case .newline: text += "\n"
            }
            return true
        }
        func caret() -> Int? { text.utf16.count }
        func setCaret(_ offset: Int) -> Bool { false }
        func pause(_ microseconds: UInt32) {}
    }

    @Test func failedPostMarksReportAndGoesBlind() {
        let field = FailingPostField(failAt: 1)
        let report = PieceTyper.type(Self.chunk, into: field)   // 5 pieces
        #expect(!report.ok)
        #expect(report.pieces == 5 && field.posts == 5)
        #expect(report.verified == 1 && report.blind == 3 && report.unresolved == 0)
        #expect(field.text == " " + Self.chunk.dropFirst(19))   // piece 2 ("but occasionally, ") lost
    }
}
