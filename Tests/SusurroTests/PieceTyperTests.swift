import Foundation
import Testing
@testable import SusurroCore

/// A text area that re-renders asynchronously (BEA-914 model of Ardia's
/// React chat input): a keystroke inserts at the caret right away, but the
/// first keystroke after a render schedules a render `renderDelay` µs later
/// that restores the selection captured at that first keystroke. Keystrokes
/// that arrive before the render fires are clobbered back to the stale caret.
@MainActor
final class StaleCaretField: PieceSink {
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
    func pause(_ microseconds: UInt32) { now += UInt64(microseconds); tick() }
    var string: String { String(decoding: text, as: UTF16.self) }
}

@MainActor
@Suite struct PieceTyperTests {
    // The 2026-12-09 specimen's chunk 2 (62 UTF-16 units, 4 pieces).
    let chunk = " but occasionally, when I'm speaking for long periods of time."

    @Test func splitsLikeTheSpecimen() {
        #expect(PieceTyper.pieces(chunk) == [.text(" but occasionally,"), .text(" when I'm speaking"),
                                             .text(" for long periods "), .text("of time.")])
        #expect(PieceTyper.pieces("ab\ncd") == [.text("ab"), .newline, .text("cd")])
        #expect(PieceTyper.pieces("") == [])
        // Never splits a grapheme: 👍🏽 is 4 UTF-16 units.
        let p = PieceTyper.pieces(String(repeating: "x", count: 16) + "👍🏽")
        #expect(p == [.text(String(repeating: "x", count: 16)), .text("👍🏽")])
    }

    /// The old fixed 2 ms pacing reproduces the specimen's p1 p4 p2 p3 order.
    @Test func naivePacingReproducesTheJumble() {
        let field = StaleCaretField(renderDelay: 5_000)
        for piece in PieceTyper.pieces(chunk) { _ = field.post(piece); field.pause(2_000) }
        #expect(field.string == " but occasionally,of time. when I'm speaking for long periods ")
    }

    @Test func pacedTypingKeepsOrderAcrossRenderDelays() {
        for delay in [0, 1_000, 3_000, 7_000, 15_000] as [UInt64] {
            let field = StaleCaretField(renderDelay: delay)
            field.text = Array("prefix".utf16); field.caretPos = 6
            var long = ""
            for i in 0..<20 { long += " sentence number \(i) of a long hands-free session." }
            let report = PieceTyper.type(long, into: field)
            #expect(field.string == "prefix" + long, "renderDelay \(delay)")
            #expect(report.unresolved == 0 && report.ok)
        }
    }

    @Test func restoresACaretThatJumpsBack() {
        // A render slower than the dwell: the caret is put back explicitly.
        let field = StaleCaretField(renderDelay: 30_000)
        let report = PieceTyper.type(chunk, into: field)
        #expect(field.string == chunk)
        #expect(report.unresolved == 0)
    }

    @Test func unreadableCaretFallsBackToBlindPacing() {
        let field = StaleCaretField(renderDelay: 0)
        field.caretReadable = false
        let report = PieceTyper.type(chunk, into: field)
        #expect(field.string == chunk)
        #expect(report.blind == 4 && report.verified == 0)
    }
}
