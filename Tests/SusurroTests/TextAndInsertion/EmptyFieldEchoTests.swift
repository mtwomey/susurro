import Foundation
import Testing
@testable import SusurroCore

/// BEA-673: empty-field shapes recorded from real AX reads (no user text).
/// Chromium reports CSS `::before { content: attr(data-placeholder) }` text as
/// the AXValue of an empty contenteditable, with AXPlaceholderValue nil; the
/// reader passes such generated (non-editable) leaf text in `placeholders`.
/// Shapes from the Hermes desktop composer (Electron) and a Chrome page
/// reproducing the Hermes, Quill and ProseMirror/Tiptap placeholder patterns.
@Suite struct EmptyFieldEchoTests {
    let stage = TextHandlingStage.standard(smartSpacing: true, autoCapitalize: true)

    func resolve(_ snap: FieldSnapshot) -> InsertContext {
        InsertContext.resolve(snapshot: snap, memoryTail: nil, pid: 1, bundleID: "any.app",
                              engine: nil, secureInput: false).0
    }

    func area(_ value: String, caret: Int, placeholders: [String] = []) -> FieldSnapshot {
        FieldSnapshot(value: value, selection: NSRange(location: caret, length: 0),
                      role: "AXTextArea", placeholders: placeholders)
    }

    /// Empty-field shapes: each must resolve to an empty `before`, so the
    /// dictation starts a sentence with no leading space.
    static let emptyShapes: [(value: String, caret: Int, placeholders: [String])] = [
        // Hermes composer: value == generated leaf, valueLen=20.
        ("What's on your mind?", 20, ["What's on your mind?"]),
        // Typed then deleted keeps a scaffolding newline (text-handling.log:
        // valueLen=23 caret=22 / valueLen=21 caret=20).
        ("Describe what you need\n", 22, ["Describe what you need"]),
        ("What's on your mind?\n", 20, ["What's on your mind?"]),
        // Quill: .ql-blank::before + <p><br></p>; ProseMirror: p.is-empty::before.
        ("Message #general\n", 16, ["Message #general"]),
        ("Type / for commands\n", 19, ["Type / for commands"]),
        // AXPlaceholderValue echoed as the value.
        ("Search", 6, ["Search"]),
        // Zero-width and newline-only fields.
        ("\u{200B}", 1, []),
        ("\n", 0, []),
        ("\u{FEFF}\n", 1, []),
        // Already empty: Zen/Slack shapes from the log, and aria-placeholder/
        // textarea/input placeholders (Chrome: value "" with AXPlaceholderValue set).
        ("", 0, ["Write a reply"]),
    ]

    @Test(arguments: emptyShapes)
    func emptyShapeResolvesToEmptyField(_ shape: (value: String, caret: Int, placeholders: [String])) {
        let ctx = resolve(area(shape.value, caret: shape.caret, placeholders: shape.placeholders))
        #expect(ctx.before == "")
        #expect(stage.apply("hello there", ctx) == "Hello there")
        #expect(stage.apply("Hello there.", ctx) == "Hello there.")
    }

    @Test func realTextIsUntouched() {
        // Real text: no generated leaves, so nothing to match; space still added.
        let ctx = resolve(area("Fix the build", caret: 13))
        #expect(ctx.before == "Fix the build")
        #expect(stage.apply("now", ctx) == " now")
        // Text that merely contains a placeholder is real text.
        let c2 = resolve(area("Ask anything you like", caret: 21, placeholders: ["Ask anything"]))
        #expect(c2.before == "Ask anything you like")
        // A native field with text and a placeholder attribute: unchanged.
        #expect(resolve(area("Dear Kim,", caret: 9, placeholders: ["Message"])).before == "Dear Kim,")
    }

    @Test func sanitizedMarksEmptyEchoAndIsIdempotent() {
        let s = area("Message #general\n", caret: 16, placeholders: ["Message #general"]).sanitized
        #expect(s.value == "" && s.emptyEcho && s.detail.contains("emptyEcho"))
        #expect(s.sanitized == s)
    }
}
