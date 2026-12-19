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

@Suite struct ContextProviderTests {
    let stage = TextHandlingStage.standard(smartSpacing: true, autoCapitalize: true)

    func resolve(_ snap: FieldSnapshot?, memory: String?) -> (InsertContext, String) {
        InsertContext.resolve(snapshot: snap, memoryTail: memory, pid: 1, bundleID: nil,
                              engine: nil, secureInput: false)
    }

    // Selection range (native fields, Gecko)

    @Test func caretPastValueEndMeansCollapsedTrailingSpace() {
        let snap = FieldSnapshot(value: "we left.", selection: NSRange(location: 9, length: 0))
        let (c, p) = resolve(snap, memory: nil)
        #expect(p == "selectionRange")
        #expect(c.before == "we left. ")
        #expect(stage.apply("it was late.", c) == "It was late.")
    }

    @Test func caretInsideValueSplitsBeforeAndAfter() {
        let (c, _) = resolve(caretSnapshot("hello", " world"), memory: nil)
        #expect(c.before == "hello")
        #expect(c.after == " world")
    }

    @Test func snapshotDetailCarriesNoText() {
        let snap = FieldSnapshot(value: "secret words", selection: NSRange(location: 3, length: 0),
                                 markerBefore: "sec", role: "AXTextArea")
        #expect(!snap.detail.contains("secret"))
        #expect(!snap.detail.contains("sec "))
        #expect(snap.detail.contains("valueLen=12"))
    }

    func buffer(_ v: String) -> FieldSnapshot { Self.buffer(v) }
    static func buffer(_ v: String) -> FieldSnapshot { FieldSnapshot(value: v, role: "AXTextArea") }

    /// Which provider answers for a snapshot and a remembered tail (no
    /// position). "none" means no context: the text is treated as a fresh start.
    static let providerCases: [(snapshot: FieldSnapshot, memory: String?, provider: String)] = [
        // text markers must be a prefix of the value
        (FieldSnapshot(value: "draft text", markerBefore: "draft"), nil, "textMarkers"),
        (FieldSnapshot(value: "draft text", markerBefore: "Page title draft"), "xyz", "none"),
        // terminals: trailing newlines after the anchor are ignored
        (buffer("x Hello there\n\n"), "Hello there.", "anchoredValue.end"),
        // editors: mid-buffer anchor without a remembered position is unknown
        (buffer(";; notes\nFirst line I said\n\nlater paragraph.\n"), "line I said", "none"),
        // an ambiguous anchor (repeated phrase, no position) does not guess
        (buffer("ok thanks\nok thanks\nmore"), "ok thanks", "none"),
        // no anchor in a readable value
        (buffer("lots of new output scrolled in"), "Hello there.", "none"),
        // no memory means no anchor
        (buffer("abc"), nil, "none"),
    ]

    @Test(arguments: providerCases)
    func providerChoice(_ row: (snapshot: FieldSnapshot, memory: String?, provider: String)) {
        let (c, p) = resolve(row.snapshot, memory: row.memory)
        #expect(p == row.provider)
        if row.provider == "none" { #expect(c.before == nil) }
    }

    // Anchored value: terminals (cursor at the end)

    @Test func terminalDeletedFullStop() {
        let (c, p) = resolve(buffer("$ echo\nHello there"), memory: "Hello there.")
        #expect(p == "anchoredValue.end")
        #expect(stage.apply("And then we left.", c) == " and then we left.")
    }

    @Test func terminalTypedSpace() {
        let (c, _) = resolve(buffer("prompt> Hello there. "), memory: "Hello there.")
        #expect(stage.apply("it was late.", c) == "It was late.")
    }

    // Anchored value: editors (cursor mid-buffer, e.g. Emacs)

    func positioned(_ tail: String, endingAt before: String, in value: String) -> RememberedInsertion {
        RememberedInsertion(tail: tail, position: ValuePosition(caretOffset: (before as NSString).length,
                                                                valueLength: (value as NSString).length))
    }

    @Test func editorCursorMidBuffer() {
        let before = ";; notes\nFirst line I said"
        let text = before + "\n\nlater paragraph.\n"
        let (c, p) = InsertContext.resolve(snapshot: buffer(text), memory: positioned("line I said", endingAt: before, in: text),
                                           pid: 1, bundleID: nil, engine: nil, secureInput: false)
        #expect(p == "anchoredValue.interior")
        #expect(c.before?.hasSuffix("First line I said") == true)
        #expect(stage.apply("And more", c) == " and more")
    }

    @Test func editorDeletedCharacterMidBuffer() {
        let original = "Intro.\nWe agreed on it.\nTail text.\n"
        let text = "Intro.\nWe agreed on it\nTail text.\n"
        let (c, p) = InsertContext.resolve(snapshot: buffer(text),
                                           memory: positioned("agreed on it.", endingAt: "Intro.\nWe agreed on it.", in: original),
                                           pid: 1, bundleID: nil, engine: nil, secureInput: false)
        #expect(p == "anchoredValue.interior")
        #expect(c.before?.hasSuffix("agreed on it") == true)
    }

    // Pluggability

    @Test func customProviderOrderIsHonoured() {
        struct Fixed: ContextProvider {
            let name = "fixed"
            func context(_ s: FieldSnapshot, memory: RememberedInsertion?) -> ProvidedContext? {
                ProvidedContext(before: "x", after: nil, source: .accessibility, provider: name)
            }
        }
        let (c, p) = InsertContext.resolve(snapshot: caretSnapshot("abc", ""), memoryTail: nil,
                                           pid: nil, bundleID: nil, engine: nil, secureInput: false,
                                           providers: [Fixed(), SelectionRangeProvider()])
        #expect(p == "fixed")
        #expect(c.before == "x")
    }

    // Repeated phrases and a space typed after the anchor (Emacs, board run)

    @Test func repeatedPhraseResolvedByRememberedPosition() {
        let first = "Hello there and then we left.\n"
        let text = first + "\nnotes\nHello there and then we left.\nmore below\n"
        let secondEnd = (first + "\nnotes\nHello there and then we left.") as NSString
        let memory = RememberedInsertion(tail: "nd then we left.",
                                         position: ValuePosition(caretOffset: secondEnd.length,
                                                                 valueLength: (text as NSString).length))
        let (c, p) = InsertContext.resolve(snapshot: buffer(text), memory: memory, pid: 1, bundleID: nil,
                                           engine: nil, secureInput: false)
        #expect(p == "anchoredValue.interior.nearest")
        #expect(c.after == "\nmore below\n")
    }

    @Test func spaceTypedAfterAnchorMidBufferIsSeen() {
        let before = "Intro.\nHello there and then we left."
        let after = "\nTail text.\n"
        let typedLength = (before + after as NSString).length
        let memory = RememberedInsertion(tail: "nd then we left.",
                                         position: ValuePosition(caretOffset: (before as NSString).length,
                                                                 valueLength: typedLength))
        // The user then typed one space after "left." before dictating.
        let now = before + " " + after
        let (c, p) = InsertContext.resolve(snapshot: buffer(now), memory: memory, pid: 1, bundleID: nil,
                                           engine: nil, secureInput: false)
        #expect(p == "anchoredValue.interior")
        #expect(c.before?.hasSuffix("left. ") == true)
        #expect(stage.apply("it was late.", c) == "It was late.")
        #expect(stage.apply("And it was late.", InsertContext(before: "we left ", source: .anchoredValue)) == "and it was late.")
    }

    @Test func deletedFullStopThenTypedSpaceMidBuffer() {
        let before = "Intro.\nHello there and then we left."
        let after = "\nTail text.\n"
        let memory = RememberedInsertion(tail: "nd then we left.",
                                         position: ValuePosition(caretOffset: (before as NSString).length,
                                                                 valueLength: (before + after as NSString).length))
        let now = "Intro.\nHello there and then we left " + after
        let (c, _) = InsertContext.resolve(snapshot: buffer(now), memory: memory, pid: 1, bundleID: nil,
                                           engine: nil, secureInput: false)
        #expect(c.before?.hasSuffix("we left ") == true)
        #expect(stage.apply("It was late.", c) == "it was late.")
    }

    // Emacs 30 NS: stale value cut at a NUL and NUL-padded (board run 04:23)

    @Test func nulCorruptedValueIsIgnored() {
        let value = "Hello there and then we left.\u{0}we left.\u{0}\u{0}\u{0}"
        let snap = FieldSnapshot(value: value, role: "AXWindow")
        #expect(snap.sanitized.value == nil)
        #expect(snap.sanitized.detail.contains("corruptValue"))
        let (c, p) = resolve(snap, memory: "we left.")
        #expect(p == "memory")
        #expect(c.before == "we left.")
    }

    // App bridge (Emacs server)

    @Test func appBridgeAnswerWinsAndIsExact() {
        let snap = FieldSnapshot(appBefore: "Hello there", appBridge: "emacs")
        let (c, p) = resolve(snap, memory: "Hello there.")
        #expect(p == "appBridge.emacs")
        #expect(c.source == .appBridge)
        #expect(stage.apply("And then we left.", c) == " and then we left.")
        #expect(!snap.detail.contains("Hello"))
    }

    @Test func emacsServerQuotingRoundTrips() {
        let s = "-a b&c\nd"
        #expect(EmacsServerProtocol.quote(s) == "&-a&_b&&c&nd")
        #expect(EmacsServerProtocol.unquote(EmacsServerProtocol.quote(s)) == s)
    }

    @Test func emacsServerReplyParsing() {
        let b64 = Data("Hello there. ".utf8).base64EncodedString()
        #expect(EmacsServerProtocol.parse(reply: "-emacs-pid 42\n-print \"\(b64)\"\n") == "Hello there. ")
        // Real Emacs 30 reply: the printed value carries a quoted newline.
        #expect(EmacsServerProtocol.parse(reply: "-emacs-pid 42\n-print \"\(b64)\"&n\n") == "Hello there. ")
        #expect(EmacsServerProtocol.parse(reply: "-emacs-pid 42\n-print \"SKIP\"\n") == nil)
        #expect(EmacsServerProtocol.parse(reply: "-emacs-pid 42\n-error void-function\n") == nil)
    }
}
