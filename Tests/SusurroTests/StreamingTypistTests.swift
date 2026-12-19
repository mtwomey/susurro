import Testing
@testable import SusurroCore

@Suite struct StreamingTypistTests {
    /// Apply edits to a simulated field and return its text.
    private func field(_ edits: [StreamingTypist.Edit?], start: String = "") -> String {
        var f = start
        for e in edits.compactMap({ $0 }) {
            f.removeLast(e.deleteBackward)
            f += e.text
        }
        return f
    }

    @Test func firstPreviewTypesNothing() {
        var s = StreamingTypist()
        #expect(s.preview("Send the") == nil)
        #expect(s.streamed.isEmpty)
    }

    @Test func streamsWordsTwoPreviewsAgreeOnExcludingLastWord() {
        var s = StreamingTypist()
        _ = s.preview("Send the inv")
        let e = s.preview("Send the invoice to acc")
        // previous minus last = [Send, the]; current minus last = [Send, the, invoice, to]
        #expect(e == .init(deleteBackward: 0, text: "Send the"))
        let e2 = s.preview("Send the invoice to accounts payable")
        #expect(e2 == .init(deleteBackward: 0, text: " invoice to"))
        #expect(s.streamed == "Send the invoice to")
    }

    @Test func commitOfAgreeingTextOnlyAppends() {
        var s = StreamingTypist()
        let edits = [s.preview("Send the inv"), s.preview("Send the invoice to acc"),
                     s.commit("Send the invoice to accounts payable.")]
        #expect(field(edits) == "Send the invoice to accounts payable.")
        #expect(s.corrections == 0)
    }

    @Test func commitCorrectsAChangedStreamedWord() {
        var s = StreamingTypist()
        let edits = [s.preview("The meeting is at three thirty"), s.preview("The meeting is at three thirty PM on"),
                     s.commit("The meeting is at 3:30 p.m.")]
        // streamed "The meeting is at three"; the final differs from "3" on:
        // Backspace "three" (5), type "3:30 p.m."
        #expect(edits[1] == .init(deleteBackward: 0, text: "The meeting is at three"))
        #expect(edits[2] == .init(deleteBackward: 5, text: "3:30 p.m."))
        #expect(field(edits) == "The meeting is at 3:30 p.m.")
        #expect(s.corrections == 1)
    }

    @Test func shorterAgreementNeverRetracts() {
        var s = StreamingTypist()
        _ = s.preview("one two three four")
        _ = s.preview("one two three four five")   // streams "one two three"
        #expect(s.streamed == "one two three")
        #expect(s.preview("one two thing") == nil)  // agreement shrinks to [one, two]: keep what's typed
        #expect(s.streamed == "one two three")
    }

    @Test func leadAndRenderAreApplied() {
        var s = StreamingTypist(lead: " ")
        _ = s.preview("And then we")
        let lower: (String) -> String = { $0.prefix(1).lowercased() + $0.dropFirst() }
        let e = s.preview("And then we left early", render: lower)
        #expect(e == .init(deleteBackward: 0, text: " and then"))
        let c = s.commit(" and then we left early.")
        #expect(c == .init(deleteBackward: 0, text: " we left early."))
    }

    @Test func caseOnlyDifferenceIsAgreementButSurfaceFollowsLatest() {
        var s = StreamingTypist()
        _ = s.preview("hello World again")
        let e = s.preview("Hello world again today", render: { $0 })
        #expect(e == .init(deleteBackward: 0, text: "Hello world"))
    }

    @Test func abandonStartsFresh() {
        var s = StreamingTypist()
        _ = s.preview("a b c"); _ = s.preview("a b c d")
        s.abandon()
        #expect(s.streamed.isEmpty)
        #expect(s.commit("a b c d.") == .init(deleteBackward: 0, text: "a b c d."))
    }

    @Test(arguments: ["", "x"])
    func emptyPreviewsAreHarmless(_ t: String) {
        var s = StreamingTypist()
        #expect(s.preview(t) == nil)
        #expect(s.preview("") == nil)
    }

    @Test func reconcileAppendsWhenStreamMatches() {
        // Field: "Hello. " + streamed "We left"; plan: type " We left early." after "Hello."
        let e = StreamingTypist.reconcile(physicalBefore: "Hello. We left", base: "Hello.", deleteCount: 0,
                                          text: " We left early.")
        #expect(e == .init(deleteBackward: 0, text: " early."))
    }

    @Test func reconcileWithRetractedMarkAndContinuation() {
        // Shown mark "." was retracted by the stream; field "Hello and then"; the
        // plan (against "Hello.") retracts the mark: delete 1, type " and then we".
        let e = StreamingTypist.reconcile(physicalBefore: "Hello and then", base: "Hello.", deleteCount: 1,
                                          text: " and then we.")
        #expect(e == .init(deleteBackward: 0, text: " we."))
    }

    @Test func reconcileFixesWrongEarlyJoin() {
        // Stream guessed continuation (mark retracted, lower case); final is a sentence break.
        let e = StreamingTypist.reconcile(physicalBefore: "Hello and then", base: "Hello.", deleteCount: 0,
                                          text: " And then.")
        #expect(e == .init(deleteBackward: 9, text: ". And then."))
    }
}
