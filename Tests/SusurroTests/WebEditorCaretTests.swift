import Foundation
import Testing
@testable import SusurroCore

/// Rich web editors whose cursor offset doesn't match their value (BEA-952).
@Suite struct WebEditorCaretTests {
    func dictate(_ text: String, value: String, caret: Int, line: String?) -> (String, String) {
        let snap = FieldSnapshot(value: value, selection: NSRange(location: caret, length: 0),
                                 lineBefore: line, role: "AXTextArea")
        let (ctx, provider) = InsertContext.resolve(snapshot: snap, memoryTail: nil, pid: 1, bundleID: nil,
                                                    engine: nil, secureInput: false)
        return (TextHandlingStage.standard(smartSpacing: true, autoCapitalize: true).apply(text, ctx), provider)
    }

    static let note = "Intro here.\n\n# Alpha\n\nThis line comes after Alpha and should not change.\n\n## Bravo\n"

    @Test func offsetInsideAnEarlierSentence() {
        let caret = (Self.note as NSString).range(of: "change.").location
        #expect(dictate("Test two.", value: Self.note, caret: caret, line: nil).0 == "test two.") // the bug
        let mid = caret - 2
        #expect(dictate("Test two.", value: Self.note, caret: mid, line: nil).0 == " test two.") // and its space
        for c in [caret, mid] {
            let r = dictate("Test two.", value: Self.note, caret: c, line: "")
            #expect(r.0 == "Test two.")
            #expect(r.1 == "selectionRange.line")
        }
    }

    /// Chromium reports a cursor on a blank line at the end of the line above.
    @Test func blankLineReportedAtEndOfLineAbove() {
        let value = "Second line here.\nAlpha"
        #expect(dictate("Test.", value: value, caret: 17, line: "").0 == "Test.")
        #expect(dictate("Test.", value: value, caret: 17, line: "\u{200B}").0 == "Test.")
    }

    @Test func midSentenceAndEndOfSentence() {
        let value = "One.\nSome bold text, and\nLast one."
        #expect(dictate("Then more", value: value, caret: 12, line: "Some bold text, and").0 == " then more")
        #expect(dictate("Then more", value: value, caret: 12, line: "Last one.").0 == " Then more")
        #expect(dictate("Then more", value: value, caret: 12, line: "Some ").0 == "then more")
    }

    /// The nearest copy of the paragraph's text wins, and keeps the text around it.
    @Test func splitKeepsSurroundingText() {
        let value = "same\nA\nsame\nB\nsame\nC"
        let snap = FieldSnapshot(value: value, selection: NSRange(location: 9, length: 0), lineBefore: "same")
        #expect(snap.split?.before == "same\nA\nsame")
        #expect(snap.split?.after == "\nB\nsame\nC")
    }

    @Test func paragraphMissingFromValue() {
        let snap = FieldSnapshot(value: "Some link text", selection: NSRange(location: 3, length: 0), lineBefore: "[a](b)")
        #expect(snap.split?.before == "\n[a](b)")
    }

    /// Agreeing offsets, and fields without a paragraph read (TextEdit, plain
    /// text fields), behave exactly as before.
    @Test func agreeingOffsetsAreUntouched() {
        for i in 0...(Self.note as NSString).length {
            let before = (Self.note as NSString).substring(to: i)
            let line = String(before.split(separator: "\n", omittingEmptySubsequences: false).last ?? "")
            for l in [nil, line] as [String?] {
                let s = FieldSnapshot(value: Self.note, selection: NSRange(location: i, length: 0), lineBefore: l).split
                #expect(s?.before == before && s?.corrected == false)
            }
        }
    }

    @Test func placeholderEchoIgnoresTheParagraph() {
        let s = FieldSnapshot(value: "Write here", selection: NSRange(location: 10, length: 0), lineBefore: "Write here",
                              placeholders: ["Write here"]).sanitized
        #expect(s.lineBefore == nil && s.split?.before == "")
    }

    @Test func detailHoldsNoText() {
        let s = FieldSnapshot(value: "secret words", selection: NSRange(location: 2, length: 0), lineBefore: "secret words")
        #expect(s.detail.contains("lineLen=12 caretFixed") && !s.detail.contains("secret"))
    }

    @Test(arguments: ["", "\n", "\u{200B}", "- ", "\u{200B}\n-\n\u{200B} ", "2. ", "• ", "- [ ] ", "- [x] "])
    func listMarkerIsTheStartOfTheLine(_ block: String) {
        #expect(FieldSnapshot.lineBefore(blockBefore: block) == "")
    }

    @Test func textBeforeALinkEndIsKept() {
        #expect(FieldSnapshot.lineBefore(blockBefore: "Some \nlink\n") == "Some \nlink")
        #expect(FieldSnapshot.lineBefore(blockBefore: "- one") == "- one")
    }
}
