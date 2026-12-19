import Foundation
import Testing
@testable import SusurroCore

/// BEA-673 (Warp): a terminal-shaped field exposes its whole buffer as AXValue
/// with no caret. With the input line empty, Warp's value ends in its prompt
/// context line, not in Susurro's last text, so the remembered text must not
/// be used as "text before the cursor". Board test 20:01-20:02Z (Warp): after
/// Enter on empty prompts, or after backspacing over the whole line, the
/// mid-buffer anchor found Susurro's text in the history -> stray space and a
/// lower-case "continuation". Shapes only; no real buffer content.
@Suite struct StaleMemoryTests {
    static let prompt = "user ~/repo git:(main) • +1 -0 "

    /// What Susurro remembers about its last insertion.
    enum Memory: Sendable, CustomTestStringConvertible {
        /// A bare tail with no position.
        case tail(String)
        /// What Susurro records after typing `typed` at the end of `value`.
        case typed(String, into: String)

        var remembered: RememberedInsertion {
            switch self {
            case .tail(let t):
                return RememberedInsertion(tail: t, position: nil)
            case .typed(let t, let value):
                let n = (value + t as NSString).length
                return RememberedInsertion(tail: t, position: ValuePosition(caretOffset: n, valueLength: n))
            }
        }
        var testDescription: String {
            switch self {
            case .tail(let t): "tail \(t.debugDescription)"
            case .typed(let t, _): "typed \(t.debugDescription) with position"
            }
        }
    }

    struct Case: Sendable, CustomTestStringConvertible {
        var name: String
        var value: String
        var memory: Memory
        var provider: String
        var text: String
        var expected: String
        var testDescription: String { name }
    }

    static let cases: [Case] = [
        // Recorded: anchoredValue.end, then the input cleared -> memory -> stray space.
        .init(name: "cleared input after dictation", value: "$ make test\nok 12 tests\n" + prompt,
              memory: .tail("check the build"), provider: "none", text: "run it again", expected: "Run it again"),
        .init(name: "command run once, tail without position",
              value: "$ make\nok\n$ git status please\nclean\n" + prompt,
              memory: .tail("git status please"), provider: "none", text: "next one", expected: "Next one"),
        // Enter ran it, then Enter twice more on empty prompts.
        .init(name: "Enter on empty prompts then dictate",
              value: "$ make\nok\n" + prompt + "check the build\nok\n" + prompt + "\n" + prompt + "\n" + prompt,
              memory: .typed("check the build", into: "$ make\nok\n" + prompt), provider: "none",
              text: "run it again", expected: "Run it again"),
        // The text survives once in the history (an earlier run), the input line was cleared.
        .init(name: "backspaced whole line", value: "$ check the build\nok\n" + prompt,
              memory: .typed("check the build", into: "$ check the build\nok\n" + prompt), provider: "none",
              text: "new sentence", expected: "New sentence"),
        // A continuation on the input line still gets its space.
        .init(name: "continuation on the input line", value: "$ make\nok\n" + prompt + "check the build",
              memory: .typed("check the build", into: "$ make\nok\n" + prompt), provider: "anchoredValue.end",
              text: "now", expected: " now"),
    ]

    @Test(arguments: cases)
    func warpBuffer(_ c: Case) {
        let stage = TextHandlingStage.standard(smartSpacing: true, autoCapitalize: true)
        let (ctx, p) = InsertContext.resolve(snapshot: FieldSnapshot(value: c.value, role: "AXTextArea"),
                                             memory: c.memory.remembered, pid: 1, bundleID: nil,
                                             engine: nil, secureInput: false)
        #expect(p == c.provider)
        #expect(stage.apply(c.text, ctx) == c.expected)
    }
}
