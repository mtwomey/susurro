import Foundation

/// Hands-free streaming proof of concept (BEA-941, board decision 3bf42a6b).
///
/// While a hands-free chunk is still being spoken, the app transcribes the
/// chunk-so-far every ~1.5 s and feeds each provisional transcript to
/// `preview(_:)`. Only words that two consecutive previews agree on (ignoring
/// each preview's last, possibly half-heard word) are streamed into the field.
/// When the chunk ends, `commit(_:)` receives the exact text the normal
/// pipeline would have typed for the chunk, and returns the edit (Backspaces
/// over the streamed tail that differs, then the rest). So the final field
/// text is identical to the non-streaming path.
///
/// Pure value type: no typing, no AX. The caller applies each `Edit` and is
/// responsible for the correction guard (only Backspace when the field is
/// readable and the streamed text still sits right before the cursor;
/// otherwise call `abandon()` and fall back to typing the commit fresh).
public struct StreamingTypist: Sendable, Equatable {
    /// One field edit: delete `deleteBackward` characters, then type `text`.
    public struct Edit: Sendable, Equatable {
        public var deleteBackward: Int
        public var text: String
        public init(deleteBackward: Int = 0, text: String = "") {
            self.deleteBackward = deleteBackward
            self.text = text
        }
        public var isEmpty: Bool { deleteBackward == 0 && text.isEmpty }
    }

    /// Text streamed into the field for the current chunk (exactly what was typed).
    public private(set) var streamed = ""
    /// Corrections (edits with Backspace) issued for the current chunk.
    public private(set) var corrections = 0
    /// Leading separator for the chunk's streamed text (e.g. " " after earlier text).
    public var lead: String
    private var lastWords: [String]?

    public init(lead: String = "") { self.lead = lead }

    /// Feed one provisional transcript of the chunk-so-far. `render` turns the
    /// agreed words into the surface text the app would type for them (case,
    /// spacing rules); identity by default. Returns nil when nothing changes.
    public mutating func preview(_ text: String, render: (String) -> String = { $0 }) -> Edit? {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        defer { lastWords = words }
        guard let previous = lastWords else { return nil }
        let a = Array(previous.dropLast()), b = Array(words.dropLast())
        var n = 0
        while n < min(a.count, b.count), Self.key(a[n]) == Self.key(b[n]) { n += 1 }
        guard n > 0 else { return nil }
        let target = lead + render(b[..<n].joined(separator: " "))
        // Never retract for a merely shorter agreement; only grow or correct.
        if streamed.hasPrefix(target) { return nil }
        return apply(target)
    }

    /// The chunk ended: `final` is the text the normal path types for it
    /// (including its lead). Returns the edit that turns `streamed` into it.
    public mutating func commit(_ final: String) -> Edit {
        let edit = apply(final)
        streamed = ""; lastWords = nil
        return edit
    }

    /// Guard failed (cursor moved, field unreadable): stop streaming this
    /// chunk. The caller types the commit fresh after whatever was streamed.
    public mutating func abandon() {
        streamed = ""; lastWords = nil
    }

    public mutating func reset(lead: String) {
        self = StreamingTypist(lead: lead)
    }

    private mutating func apply(_ target: String) -> Edit {
        let common = streamed.commonPrefix(with: target)
        let edit = Edit(deleteBackward: streamed.count - common.count, text: String(target.dropFirst(common.count)))
        if edit.deleteBackward > 0 { corrections += 1 }
        streamed = target
        return edit
    }

    /// Word identity for agreement: case- and punctuation-insensitive.
    static func key(_ w: String) -> String {
        String(w.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "'" })
    }
}
