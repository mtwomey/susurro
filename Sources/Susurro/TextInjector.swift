import ApplicationServices
import CoreGraphics
import Foundation
import SusurroCore

/// Types text into the focused application by posting CGEvents.
/// Replaces the Python version's osascript keystroke injection —
/// no shell escaping, handles unicode, and supports newlines properly.
enum TextInjector {
    private static let returnKeyCode: CGKeyCode = 36

    /// Where keystrokes enter the event stream: after the session taps, so
    /// they skip Susurro's own hotkey tap (`HotkeyMonitor`). That tap runs on
    /// the main run loop, which typing blocks while it waits for the caret.
    /// Posted any earlier, the keys sit at our own tap until typing stops
    /// waiting, so no piece can ever be verified, and text landed on the wrong
    /// line (BEA-951, GitHub #35).
    private static let postLocation: CGEventTapLocation = .cgAnnotatedSessionEventTap

    /// Types `text` into the focused app. Returns `false` if any keystroke
    /// event couldn't be constructed/posted (e.g. no Accessibility/Input
    /// Monitoring permission) — callers that track "what did we just type"
    /// (Smart Spacing) should treat a `false` result as "nothing happened."
    @discardableResult
    @MainActor static func type(_ text: String) -> Bool {
        // BEA-914: pace pieces against the focused field's caret so an
        // asynchronously re-rendering web text area can't put a later piece
        // mid-chunk. Numbers only are logged, never text.
        let sink = AXCaretPieceSink(source: CGEventSource(stateID: .combinedSessionState))
        let report = PieceTyper.type(text, into: sink)
        if report.restored > 0 || report.unresolved > 0 || report.late > 0 || report.blind > 0 {
            Log.textHandling.event("typing pieces=\(report.pieces) verified=\(report.verified) restored=\(report.restored) unresolved=\(report.unresolved) blind=\(report.blind) late=\(report.late)")
        }
        return report.ok
    }

    @MainActor
    final class AXCaretPieceSink: PieceSink {
        let source: CGEventSource?
        let field: AXUIElement?
        init(source: CGEventSource?) {
            self.source = source
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString,
                                             &ref) == .success, let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() {
                field = (ref as! AXUIElement)
            } else {
                field = nil
            }
        }
        func post(_ piece: TypingPiece) -> Bool {
            switch piece {
            case .text(let s): return TextInjector.post(chunk: s, source: source, settle: false)
            case .newline: return TextInjector.pressReturn(source: source, settle: false)
            }
        }
        func caret() -> Int? {
            guard let field else { return nil }
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, &ref) == .success,
                  let ref, CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
            var range = CFRange()
            guard AXValueGetValue(ref as! AXValue, .cfRange, &range), range.location != kCFNotFound,
                  range.length == 0 else { return nil }
            return range.location
        }
        func setCaret(_ offset: Int) -> Bool {
            guard let field else { return false }
            var range = CFRange(location: offset, length: 0)
            guard let value = AXValueCreate(.cfRange, &range) else { return false }
            return AXUIElementSetAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, value) == .success
        }
        func text(in range: Range<Int>) -> String? { field.flatMap { AXFieldText.string($0, in: range) } }
        func length() -> Int? { field.flatMap { AXFieldText.length($0) } }
        func pause(_ microseconds: UInt32) { usleep(microseconds) }
    }

    @discardableResult
    static func post(chunk: String, source: CGEventSource?, settle: Bool = true) -> Bool {
        let utf16 = Array(chunk.utf16)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
        else { return false }
        utf16.withUnsafeBufferPointer { buf in
            down.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
        }
        down.post(tap: postLocation)
        up.post(tap: postLocation)
        if settle { usleep(2_000) } // small settle time between chunks
        return true
    }

    /// Delete `count` characters before the cursor (Backspace). Only used to
    /// retract a hands-free end mark Susurro itself just typed, after the
    /// caller verified it sits right before the cursor (BEA-657).
    @discardableResult
    static func deleteBackward(_ count: Int) -> Bool {
        let source = CGEventSource(stateID: .combinedSessionState)
        for _ in 0..<count {
            guard let down = CGEvent(keyboardEventSource: source, virtualKey: 51, keyDown: true),
                  let up = CGEvent(keyboardEventSource: source, virtualKey: 51, keyDown: false)
            else { return false }
            down.post(tap: postLocation)
            up.post(tap: postLocation)
            usleep(2_000)
        }
        return true
    }

    @discardableResult
    static func pressReturn(source: CGEventSource?, settle: Bool = true) -> Bool {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: returnKeyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: returnKeyCode, keyDown: false)
        else { return false }
        down.post(tap: postLocation)
        up.post(tap: postLocation)
        if settle { usleep(2_000) }
        return true
    }
}
