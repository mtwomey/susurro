import AppKit
import ApplicationServices
// BEA-914 harness: types a scripted long hands-free session into the focused
// scratch field of the frontmost app (must match argv[2]), naive (old 2 ms
// pacing) or paced (PieceTyper), then diffs the field value with the expected
// concatenation. Aborts if the frontmost app changes.
let mode = CommandLine.arguments[1], bundle = CommandLine.arguments[2]
let chunks = Int(CommandLine.arguments.count > 3 ? CommandLine.arguments[3] : "12")!
func front() -> String? { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }
guard front() == bundle else { print("ABORT frontmost=\(front() ?? "-")"); exit(2) }
var ref: CFTypeRef?
if let app = NSWorkspace.shared.frontmostApplication {
    // Chromium/Electron only expose the focused element once asked to.
    let el = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetAttributeValue(el, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    usleep(300_000)
}
let appEl = AXUIElementCreateApplication(NSWorkspace.shared.frontmostApplication!.processIdentifier)
var focusErr = AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &ref)
for _ in 0..<10 where focusErr != .success { usleep(200_000); focusErr = AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &ref) }
guard focusErr == .success else { print("ABORT no focus err=\(focusErr.rawValue)"); exit(2) }
let field = ref as! AXUIElement
var roleRef: CFTypeRef?
AXUIElementCopyAttributeValue(field, kAXRoleAttribute as CFString, &roleRef)
guard (roleRef as? String) == "AXTextArea" else { print("ABORT focused role=\((roleRef as? String) ?? "-") (need a scratch AXTextArea)"); exit(2) }
var v0: CFTypeRef?; AXUIElementCopyAttributeValue(field, kAXValueAttribute as CFString, &v0)
guard ((v0 as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { print("ABORT field not empty"); exit(2) }
final class Sink: PieceSink {
    let src = CGEventSource(stateID: .combinedSessionState); let field: AXUIElement; var aborted = false
    init(_ f: AXUIElement) { field = f }
    func post(_ p: TypingPiece) -> Bool {
        if front() != bundle { aborted = true; return false }
        let u: [UInt16]; var key: CGKeyCode = 0
        switch p { case .text(let s): u = Array(s.utf16); case .newline: u = []; key = 36 }
        let d = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: true)!, up = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: false)!
        if !u.isEmpty { u.withUnsafeBufferPointer { d.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress) } }
        d.post(tap: .cghidEventTap); up.post(tap: .cghidEventTap); return true
    }
    func caret() -> Int? {
        var r: CFTypeRef?; guard AXUIElementCopyAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, &r) == .success, let r else { return nil }
        var range = CFRange(); guard AXValueGetValue(r as! AXValue, .cfRange, &range), range.length == 0 else { return nil }; return range.location
    }
    func setCaret(_ o: Int) -> Bool { var range = CFRange(location: o, length: 0); return AXUIElementSetAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, AXValueCreate(.cfRange, &range)!) == .success }
    func text(in range: Range<Int>) -> String? { AXFieldText.string(field, in: range) }
    func length() -> Int? { AXFieldText.length(field) }
    func pause(_ us: UInt32) { usleep(us) }
}
let sink = Sink(field)
let words = ["alpha","bravo","charlie","delta","echo","foxtrot","golf","hotel","india","juliet","kilo","lima"]
var expected = "", restored = 0, unresolved = 0
for i in 0..<chunks {
    var c = " [\(i)]"; for j in 0..<(4 + (i * 7) % 30) { c += " " + words[(i + j) % words.count] }; c += "."
    if mode == "naive" { for p in PieceTyper.pieces(c) { _ = sink.post(p); usleep(2_000) } }
    else { let r = PieceTyper.type(c, into: sink); restored += r.restored; unresolved += r.unresolved }
    if sink.aborted { print("ABORT focus changed"); exit(2) }
    expected += c; usleep(400_000)
}
usleep(500_000)
var v: CFTypeRef?; AXUIElementCopyAttributeValue(field, kAXValueAttribute as CFString, &v)
let got = (v as? String) ?? ""
let ok = got.trimmingCharacters(in: .whitespacesAndNewlines) == expected.trimmingCharacters(in: .whitespacesAndNewlines)
if !ok { print("  got: " + String(got.prefix(300)).debugDescription) }
print("mode=\(mode) app=\(bundle) chunks=\(chunks) chars=\(expected.utf16.count) got=\(got.utf16.count) match=\(ok) restored=\(restored) unresolved=\(unresolved)")
