import Foundation

// BEA-914. Hands-free chunks are typed as several CGEvent "pieces" (about 18
// UTF-16 units each; keyboardSetUnicodeString won't carry more). Posted 2 ms
// apart, a web text area that re-renders asynchronously (Ardia's React chat
// input) can put its caret back to a stale offset while later pieces are
// still arriving. The next piece then lands mid-chunk (2026-12-09 specimen:
// pieces p1 p4 p2 p3). PieceTyper paces the pieces: after each one it waits
// (bounded) for the field's caret to reach the expected offset. If the caret
// settles somewhere else *and the field's own text shows the piece landed*,
// it puts the caret back before the next piece. Fields without a readable
// caret fall back to a slower fixed pace.
//
// BEA-951 (GitHub #35). A caret that isn't at the expected offset does not
// prove it jumped: the keystrokes may not have been processed yet, or the
// field's AX offsets may not match the typed length (Obsidian Live Preview
// hides and reveals heading marks). Moving the caret then puts the text on
// another line. So the caret is only ever moved after the text at the
// expected place has been read back; otherwise the rest of the chunk is typed
// blind, which keeps its order because key events are queued.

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
    /// The field's text at `range` (same UTF-16 offsets as `caret()`), or nil
    /// if it can't be read or the range is out of bounds.
    func text(in range: Range<Int>) -> String?
    /// The field's length in UTF-16 units, or nil if it can't be read.
    func length() -> Int?
    /// Block for `microseconds`.
    func pause(_ microseconds: UInt32)
}

public extension PieceSink {
    // A sink that can't read text can't prove a piece landed, so its caret is
    // never moved.
    func text(in range: Range<Int>) -> String? { nil }
    func length() -> Int? { nil }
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
        /// Longest total wait per chunk for keystrokes the field hasn't
        /// processed yet (caret still where the piece started). After that
        /// the rest is typed blind.
        public var lateBudgetMicros: UInt32 = 250_000
        /// Poll interval during that wait. Coarser than `pollMicros`, so the
        /// time spent in AX calls doesn't stretch the wait far past the budget.
        public var latePollMicros: UInt32 = 10_000
        public init() {}
    }

    /// What happened, for numbers-only logging (never text).
    public struct Report: Equatable, Sendable {
        public var pieces = 0
        public var verified = 0
        /// Pieces after which the caret was put back to where it belonged.
        public var restored = 0
        /// Pieces after which the caret never matched and wasn't moved, or
        /// didn't stay where it was put.
        public var unresolved = 0
        public var blind = 0
        /// 1 if the chunk went blind because the field was slow to process
        /// keystrokes.
        public var late = 0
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
        var lateBudget = tuning.lateBudgetMicros
        for piece in all {
            report.pieces += 1
            let landing = expected.map { Landing(piece: piece, start: $0, sink: sink) }
            guard sink.post(piece) else { report.ok = false; expected = nil; continue }
            sink.pause(tuning.minGapMicros)
            guard let landing else {
                report.blind += 1
                sink.pause(tuning.blindGapMicros)
                continue
            }
            expected = landing.target
            switch settle(landing, sink: sink, tuning: tuning, lateBudget: &lateBudget) {
            case .verified: report.verified += 1
            case .restored: report.restored += 1
            case .unreadable:
                // Caret became unreadable mid-chunk: stop verifying.
                report.blind += 1
                expected = nil
                sink.pause(tuning.blindGapMicros)
            case .late:
                report.late += 1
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

    enum Settle { case verified, restored, unreadable, unresolved, late }

    /// Where one piece should land, and what the field held there before it
    /// was posted.
    @MainActor
    struct Landing {
        let start: Int
        let target: Int
        private let want: String
        private let lengthBefore: Int?
        private let textBefore: String?

        init(piece: TypingPiece, start: Int, sink: PieceSink) {
            self.start = start
            target = start + piece.length
            switch piece {
            case .text(let s): want = Self.normalized(s)
            case .newline: want = "\n"
            }
            lengthBefore = sink.length()
            textBefore = sink.text(in: start..<target).map(Self.normalized)
        }

        /// True only if the field's text shows the piece at [start, target].
        /// If the same text was already there (dictating a word in front of
        /// an identical one), the field must also have grown by the piece.
        func proved(by sink: PieceSink) -> Bool {
            guard let now = sink.text(in: start..<target), Self.normalized(now) == want else { return false }
            guard let before = lengthBefore, let after = sink.length() else { return false }
            if textBefore != want, after > before { return true }
            return after - before == target - start
        }

        /// Web text areas turn some typed spaces into no-break spaces.
        private static func normalized(_ s: String) -> String {
            s.replacingOccurrences(of: "\u{00A0}", with: " ")
        }
    }

    /// Wait until the caret reads the target and stays there for the dwell.
    /// A caret that settles elsewhere is put back once (then re-checked), but
    /// only when the field's text proves the piece landed.
    @MainActor
    static func settle(_ landing: Landing, sink: PieceSink, tuning: Tuning, lateBudget: inout UInt32) -> Settle {
        let target = landing.target
        var restoredOnce = false
        var waited: UInt32 = 0
        var stableFor: UInt32 = 0
        while true {
            guard let seen = sink.caret() else { return .unreadable }
            var late = false
            if seen == target {
                if stableFor >= tuning.dwellMicros { return restoredOnce ? .restored : .verified }
                stableFor += tuning.pollMicros
            } else {
                stableFor = 0
                // Give the field time to catch up first; a caret still short
                // of the target may just be lagging.
                if waited >= tuning.dwellMicros {
                    if restoredOnce { return .unresolved }
                    if landing.proved(by: sink) {
                        // The piece may have landed between the two reads:
                        // only move a caret that is still in the wrong place.
                        if sink.caret() == seen {
                            guard sink.setCaret(target) else { return .unresolved }
                            restoredOnce = true
                        }
                    } else if seen == landing.start {
                        late = true
                    }
                }
            }
            if late {
                // Not processed yet. Wait, and never move the caret forward.
                guard lateBudget >= tuning.latePollMicros else { return .late }
                lateBudget -= tuning.latePollMicros
                sink.pause(tuning.latePollMicros)
            } else {
                if waited >= tuning.settleMicros + tuning.dwellMicros * 2 {
                    return sink.caret() == target ? (restoredOnce ? .restored : .verified) : .unresolved
                }
                waited += tuning.pollMicros
                sink.pause(tuning.pollMicros)
            }
        }
    }
}
