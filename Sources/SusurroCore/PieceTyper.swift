import Foundation

// BEA-914. Hands-free chunks are typed as several CGEvent "pieces" (about 18
// UTF-16 units each; keyboardSetUnicodeString won't carry more). Posted 2 ms
// apart, a web text area that re-renders asynchronously (Ardia's React chat
// input) can put its caret back to a stale offset while later pieces are
// still arriving. The next piece then lands mid-chunk (2026-12-09 specimen:
// pieces p1 p4 p2 p3). PieceTyper paces the pieces: after each one it waits
// (bounded) for the field's caret to reach the expected offset. If the caret
// settles somewhere else it puts it back before the next piece. Fields
// without a readable caret fall back to a slower fixed pace.

/// One keystroke unit of a chunk.
public enum TypingPiece: Equatable, Sendable {
    case text(String)
    case newline

    /// UTF-16 units the piece adds at the caret.
    public var length: Int {
        switch self {
        case .text(let s): return s.utf16.count
        case .newline: return 1
        }
    }
}

/// The side effects PieceTyper needs. The app wires CGEvents + AX; tests use
/// a simulated field.
@MainActor
public protocol PieceSink: AnyObject {
    /// Post one piece's keystrokes. False if an event couldn't be built.
    func post(_ piece: TypingPiece) -> Bool
    /// The focused field's caret (UTF-16 offset), or nil if it can't be read.
    func caret() -> Int?
    /// Move the caret to `offset`. False if the field refused.
    func setCaret(_ offset: Int) -> Bool
    /// Block for `microseconds`.
    func pause(_ microseconds: UInt32)
}

public enum PieceTyper {
    /// Max UTF-16 units per CGEvent.
    public static let maxPieceUTF16 = 18

    public struct Tuning: Sendable {
        /// Gap after every piece (the pre-BEA-914 fixed delay).
        public var minGapMicros: UInt32 = 2_000
        /// Poll interval while waiting for the caret.
        public var pollMicros: UInt32 = 2_000
        /// Longest wait for the caret to reach the expected offset.
        public var settleMicros: UInt32 = 120_000
        /// Gap used when the caret can't be read (no verification possible).
        public var blindGapMicros: UInt32 = 12_000
        /// After the caret first reads right, it must stay there this long
        /// (about one display frame) before the next piece: a deferred
        /// re-render that restores a stale selection shows up inside it.
        public var dwellMicros: UInt32 = 20_000
        public init() {}
    }

    /// What happened, for numbers-only logging (never text).
    public struct Report: Equatable, Sendable {
        public var pieces = 0
        public var verified = 0
        /// Pieces after which the caret was put back to where it belonged.
        public var restored = 0
        /// Pieces after which the caret never matched and couldn't be fixed.
        public var unresolved = 0
        public var blind = 0
        public var ok = true
        public init() {}
    }

    /// Split `text` into pieces: lines separated by `.newline`, each line in
    /// runs of at most `maxPieceUTF16` UTF-16 units, never splitting a
    /// Character (grapheme). A single Character longer than the limit becomes
    /// its own piece.
    public static func pieces(_ text: String, maxUTF16: Int = maxPieceUTF16) -> [TypingPiece] {
        var out: [TypingPiece] = []
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        for (index, line) in lines.enumerated() {
            if index > 0 { out.append(.newline) }
            var current = ""
            var units = 0
            for ch in line {
                let n = String(ch).utf16.count
                if units > 0 && units + n > maxUTF16 {
                    out.append(.text(current)); current = ""; units = 0
                }
                // BEA-920: Herdr (GPUI) drops a whole multi-character event
                // whose text starts with a space; a lone " " event arrives.
                // A piece never starts with whitespace unless it is that
                // single character on its own.
                if units == 0 && ch.isWhitespace {
                    out.append(.text(String(ch)))
                    continue
                }
                current.append(ch); units += n
            }
            if !current.isEmpty { out.append(.text(current)) }
        }
        return out
    }

    /// Type `text` through `sink` with caret verification between pieces.
    @MainActor
    public static func type(_ text: String, into sink: PieceSink, tuning: Tuning = Tuning()) -> Report {
        var report = Report()
        let all = pieces(text)
        guard !all.isEmpty else { return report }
        var expected = sink.caret()
        for piece in all {
            report.pieces += 1
            guard sink.post(piece) else { report.ok = false; expected = nil; continue }
            sink.pause(tuning.minGapMicros)
            guard let start = expected else {
                report.blind += 1
                sink.pause(tuning.blindGapMicros)
                continue
            }
            let target = start + piece.length
            expected = target
            switch settle(at: target, sink: sink, tuning: tuning) {
            case .verified: report.verified += 1
            case .restored: report.restored += 1
            case .unreadable:
                // Caret became unreadable mid-chunk: stop verifying.
                report.blind += 1
                expected = nil
                sink.pause(tuning.blindGapMicros)
            case .unresolved:
                report.unresolved += 1
                expected = nil
                sink.pause(tuning.blindGapMicros)
            }
        }
        return report
    }

    enum Settle { case verified, restored, unreadable, unresolved }

    /// Wait until the caret reads `target` and stays there for the dwell. A
    /// caret that settles elsewhere is put back once (then re-checked).
    @MainActor
    static func settle(at target: Int, sink: PieceSink, tuning: Tuning) -> Settle {
        var restoredOnce = false
        var waited: UInt32 = 0
        var stableFor: UInt32 = 0
        while true {
            guard let seen = sink.caret() else { return .unreadable }
            if seen == target {
                if stableFor >= tuning.dwellMicros { return restoredOnce ? .restored : .verified }
                stableFor += tuning.pollMicros
            } else {
                stableFor = 0
                // Give the field time to catch up first; a caret still short
                // of the target may just be lagging.
                if waited >= tuning.dwellMicros {
                    if restoredOnce || !sink.setCaret(target) { return .unresolved }
                    restoredOnce = true
                }
            }
            if waited >= tuning.settleMicros + tuning.dwellMicros * 2 {
                return sink.caret() == target ? (restoredOnce ? .restored : .verified) : .unresolved
            }
            sink.pause(tuning.pollMicros)
            waited += tuning.pollMicros
        }
    }
}
