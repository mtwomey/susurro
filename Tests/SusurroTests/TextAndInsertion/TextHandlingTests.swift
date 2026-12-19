import Foundation

/// A native text field with the caret between `before` and `after`.
func caretSnapshot(_ before: String, _ after: String) -> FieldSnapshot {
    FieldSnapshot(value: before + after,
                  selection: NSRange(location: (before as NSString).length, length: 0),
                  role: "AXTextField")
}
import Testing
@testable import SusurroCore

/// Fixtures for the three BEA-647 symptoms plus the empty-field policy.
@Suite struct TextHandlingTests {
    let stage = TextHandlingStage.standard(smartSpacing: true, autoCapitalize: true)

    func ax(_ before: String?, after: String? = nil) -> InsertContext {
        InsertContext.resolve(snapshot: before.map { caretSnapshot($0, after ?? "") },
                              memoryTail: nil, pid: 42, bundleID: "com.example",
                              engine: .parakeet, secureInput: false).0
    }

    // MARK: symptom 1 — stray leading space in an empty field

    @Test func emptyFieldAfterEnterToSendGetsNoLeadingSpace() {
        // Memory still holds the last message's tail (same pid), but the AX
        // read says the field is empty: Accessibility wins.
        let ctx = InsertContext.resolve(snapshot: FieldSnapshot(value: "", role: "AXTextArea"),
                                        memoryTail: "there.", pid: 42, bundleID: nil,
                                        engine: .whisper, secureInput: false).0
        #expect(ctx.source == .accessibility)
        #expect(stage.apply("Next message.", ctx) == "Next message.")
    }

    /// One row per stage decision: `before` is the text left of the caret
    /// (read via AX); nil means unknown context, treated as an empty field.
    struct ApplyCase: Sendable, CustomTestStringConvertible {
        var text: String
        var before: String?
        var expected: String
        var smartSpacing = true
        var autoCapitalize = true
        var testDescription: String { "\(text.debugDescription) after \(before?.debugDescription ?? "unknown")"
            + (smartSpacing ? "" : " smartSpacing=off") + (autoCapitalize ? "" : " autoCapitalize=off") }
    }

    static let applyCases: [ApplyCase] = [
        // unknown context is treated as an empty field
        .init(text: "hello there", before: nil, expected: "Hello there"),
        .init(text: " hello", before: nil, expected: "Hello"),
        // symptom 2 — double space after a user-typed space
        .init(text: "We should go", before: "I think ", expected: "we should go"),
        .init(text: "we should go", before: "I think\t", expected: "we should go"),
        // cleanup's leading whitespace is dropped
        .init(text: "  we should go", before: "I think ", expected: "we should go"),
        .init(text: "  we should go", before: "I think", expected: " we should go"),
        // symptom 3 — capital letter on a continuation
        .init(text: "We should go", before: "I think", expected: " we should go"),
        .init(text: "We should go", before: "Well,", expected: " we should go"),
        // continuation keeps the pronoun I and internal capitals
        .init(text: "I agree", before: "and so", expected: " I agree"),
        .init(text: "I'm in", before: "and so", expected: " I'm in"),
        .init(text: "iOS is fine", before: "and", expected: " iOS is fine"),
        .init(text: "NASA called", before: "and", expected: " NASA called"),
        .init(text: "McDonald said", before: "and", expected: " McDonald said"),
        // after a sentence end: capitalise
        .init(text: "we should go", before: "Done.", expected: " We should go"),
        .init(text: "we should go", before: "Really? ", expected: "We should go"),
        .init(text: "we should go", before: "He said \"stop.\"", expected: " We should go"),
        .init(text: "we should go", before: "Line one\n", expected: "We should go"),
        // leading-space rules: no space after openers or before attached punctuation
        .init(text: "see above", before: "note (", expected: "see above"),
        .init(text: "hello", before: "she said \"", expected: "hello"),
        .init(text: "hello", before: "she said \"hi\"", expected: " hello"),
        .init(text: ", and more", before: "this", expected: ", and more"),
        // toggles: smart spacing off leaves spacing and continuation alone
        .init(text: "We should go", before: "I think", expected: "We should go", smartSpacing: false),
        .init(text: "hello", before: nil, expected: "Hello", smartSpacing: false),
        // toggles: auto-capitalize off never upper-cases
        .init(text: "hello", before: nil, expected: "hello", autoCapitalize: false),
        .init(text: "Hello", before: "so", expected: " hello", autoCapitalize: false),
    ]

    @Test(arguments: applyCases)
    func stageApply(_ c: ApplyCase) {
        let s = TextHandlingStage.standard(smartSpacing: c.smartSpacing, autoCapitalize: c.autoCapitalize)
        #expect(s.apply(c.text, c.before.map { ax($0) } ?? .unknown) == c.expected)
    }

    // MARK: context resolution

    @Test func memoryIsFallbackWhenAccessibilityUnreadable() {
        let ctx = InsertContext.resolve(snapshot: .nothing, memoryTail: "go",
                                        pid: 1, bundleID: nil, engine: nil, secureInput: false).0
        #expect(ctx.source == .selfTracked)
        #expect(stage.apply("And then", ctx) == " and then")
        let none = InsertContext.resolve(snapshot: nil, memoryTail: nil,
                                         pid: 1, bundleID: nil, engine: nil, secureInput: false).0
        #expect(none.source == .none)
        #expect(none.before == nil)
    }

    @Test func secureFieldYieldsNoContext() {
        let a = InsertContext.resolve(snapshot: .secureField, memoryTail: "x",
                                      pid: 1, bundleID: nil, engine: nil, secureInput: false).0
        let b = InsertContext.resolve(snapshot: caretSnapshot("abc", ""), memoryTail: "x",
                                      pid: 1, bundleID: nil, engine: nil, secureInput: true).0
        #expect(a.secureInput && a.before == nil && a.source == .none)
        #expect(b.secureInput && b.before == nil && b.source == .none)
    }

    @Test func postProcessorCanDeferSentenceCase() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("th-rules-\(UUID().uuidString).json")
        let p = PostProcessor(userRulesURL: url)
        #expect(p.process("hello there", applySentenceCase: false).first == "h")
        #expect(p.process("hello there").first == "H")
    }
}
