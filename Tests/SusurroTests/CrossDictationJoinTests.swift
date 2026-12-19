import Foundation
import Testing
@testable import SusurroCore

struct CrossDictationJoinTests {
    static let t0 = Date(timeIntervalSince1970: 1_000_000)
    var t0: Date { Self.t0 }

    static func prev(_ typed: String = "Yesterday I went to the store.", pid: pid_t = 42,
                     field: String? = "f1", position: ValuePosition? = nil) -> CrossDictationJoin.Previous {
        .init(typed: typed, pid: pid, fieldID: field, endedAt: t0, position: position)
    }

    static func cur(before: String? = "Notes: Yesterday I went to the store.", pid: pid_t = 42, field: String? = "f1",
                    after: String? = nil, gap: TimeInterval = 3, position: ValuePosition? = nil,
                    typed: Int? = 0) -> CrossDictationJoin.Current {
        .init(pid: pid, fieldID: field, startedAt: t0.addingTimeInterval(gap), before: before,
              after: after, position: position, userKeystrokesSince: typed)
    }

    @Test func eligibleWhenUntouchedAndSoon() {
        let v = CrossDictationJoin.check(previous: Self.prev(), current: Self.cur())
        #expect(v == .eligible(mark: ".", previousBody: "Yesterday I went to the store"))
    }

    @Test func leadingSpaceInTypedTextIsIgnored() {
        let v = CrossDictationJoin.check(previous: Self.prev(" And bought bananas."),
                                         current: Self.cur(before: "the store. And bought bananas."))
        #expect(v == .eligible(mark: ".", previousBody: "And bought bananas"))
    }

    static let guardCases: [(previous: CrossDictationJoin.Previous?, current: CrossDictationJoin.Current,
                             reason: CrossDictationJoin.Reason)] = [
        (nil, cur(), .noPrevious),
        (prev(), cur(pid: 7), .differentApp),
        (prev(), cur(field: "f2"), .differentField),
        (prev(), cur(gap: 30), .gapTooLong),
        (prev(), cur(gap: -1), .gapTooLong),
        (prev("Are you coming?"), cur(before: "Are you coming?"), .noPeriod),
        (prev("Great!"), cur(before: "Great!"), .noPeriod),
        (prev("Wait..."), cur(before: "Wait..."), .noPeriod),
        (prev("no mark"), cur(before: "no mark"), .noPeriod),
        // User edited the text (changed a word, or removed the period).
        (prev(), cur(before: "Yesterday I went to the shop."), .edited),
        (prev(), cur(before: "Yesterday I went to the store"), .edited),
        // User typed after it (even a space).
        (prev(), cur(before: "Yesterday I went to the store. "), .edited),
        (prev(), cur(typed: 2), .typedSince),
        // Cursor moved back into the text.
        (prev(), cur(after: " more text"), .textAfterCursor),
        (prev(position: .init(caretOffset: 30, valueLength: 30)),
         cur(position: .init(caretOffset: 30, valueLength: 31)), .positionMoved),
        // Cannot read the field: never delete blind.
        (prev(), cur(before: nil), .unreadable),
    ]

    @Test(arguments: guardCases)
    func guards(_ c: (previous: CrossDictationJoin.Previous?, current: CrossDictationJoin.Current,
                      reason: CrossDictationJoin.Reason)) {
        #expect(CrossDictationJoin.check(previous: c.previous, current: c.current) == .ineligible(c.reason))
    }

    @Test func unknownFieldIDsDoNotBlock() {
        let v = CrossDictationJoin.check(previous: Self.prev(field: nil), current: Self.cur(field: "f1"))
        if case .eligible = v {} else { Issue.record("expected eligible, got \(v)") }
    }

    @Test func continuationDeletesOneMarkAndLowercases() {
        let e = CrossDictationJoin.edit(decision: .continuation, next: " And bought bananas.")
        #expect(e.deleteBackward == 1)
        #expect(e.text == " and bought bananas.")
        let i = CrossDictationJoin.edit(decision: .continuation, next: " I think so.")
        #expect(i.text == " I think so.")
    }

    @Test func breakKeepsEverything() {
        #expect(CrossDictationJoin.edit(decision: .sentenceBreak, next: " Today I plan.") == (0, " Today I plan."))
        #expect(CrossDictationJoin.edit(decision: .unmatched, next: " Today I plan.") == (0, " Today I plan."))
    }

    @Test func boardRepro() {
        // "Yesterday I went to the store. And bought bananas." split mid-sentence.
        let d = HandsFreeJoin.decide(previousBody: "Yesterday I went to the store",
                                     jointText: "went to the store and bought bananas.")
        #expect(d == .continuation)
        let d2 = HandsFreeJoin.decide(previousBody: "And bought bananas",
                                      jointText: "and bought bananas. Today I plan.")
        #expect(d2 == .sentenceBreak)
    }

    static let worthDecidingCases: [(previous: CrossDictationJoin.Previous?, pid: pid_t, gap: TimeInterval,
                                     worth: Bool)] = [
        (prev(), 42, 5, true),
        (prev(), 7, 5, false),            // another app
        (prev(), 42, 60, false),          // too late
        (prev("Really?"), 42, 5, false),  // no full stop to join across
        (nil, 42, 0, false),
    ]

    @Test(arguments: worthDecidingCases)
    func worthDecidingPrecheck(_ c: (previous: CrossDictationJoin.Previous?, pid: pid_t, gap: TimeInterval,
                                     worth: Bool)) {
        #expect(CrossDictationJoin.worthDeciding(previous: c.previous, pid: c.pid,
                                                 startedAt: Self.t0.addingTimeInterval(c.gap)) == c.worth)
    }

    @Test func speechBoundsOfAWholeClip() {
        // 1 s silence, 1 s tone, 1 s silence at 16 kHz.
        var samples = [Float](repeating: 0.0005, count: 48_000)
        for i in 16_000..<32_000 { samples[i] = 0.2 * sin(Float(i) * 0.1) }
        let b = CrossDictationJoin.speechBounds(samples)
        #expect(b != nil)
        if let b {
            #expect(abs(b.first - 16_000) <= 640)
            #expect(abs(b.last - 32_000) <= 640)
        }
        #expect(CrossDictationJoin.speechBounds([Float](repeating: 0, count: 16_000)) == nil)
    }

    // Board run 21:47Z: the dictation after a continuation was refused as
    // "moved" because the recorded position ignored the retracted full stop.
    @Test func positionAccountsForRetractedMark() {
        let before = "Yesterday I went to the store."
        let typed = " and bought bananas."
        let p = ValuePosition.afterInsertion(before: before, value: before, typed: typed, deletedBackward: 1)
        let field = "Yesterday I went to the store" + typed
        #expect(p == ValuePosition(caretOffset: (field as NSString).length, valueLength: (field as NSString).length))
        let v = CrossDictationJoin.check(
            previous: .init(typed: typed, pid: 42, fieldID: nil, endedAt: t0, position: p),
            current: .init(pid: 42, fieldID: nil, startedAt: t0.addingTimeInterval(2), before: field, after: "",
                           position: .init(caretOffset: (field as NSString).length, valueLength: (field as NSString).length)))
        if case .eligible = v {} else { Issue.record("expected eligible, got \(v)") }
    }

    // Board run 21:47:43-46Z: after the user deleted text, an insertion with
    // unknown context glued its text onto the stale tail, so the next
    // dictation could not anchor ("unreadable") and was capitalised.
    @Test func unknownContextStartsAFreshTail() {
        var m = DictationMemory()
        m.recordTyped(" to go for a bike ride.", intoPID: 1)
        m.recordTyped("Today I plan.", intoPID: 1, continuesTail: false)
        #expect(m.tailIfStillFocused(pid: 1) == "Today I plan.")
        var glued = DictationMemory()
        glued.recordTyped(" to go for a bike ride.", intoPID: 1)
        glued.recordTyped(" Today I plan.", intoPID: 1)
        #expect(glued.tailIfStillFocused(pid: 1) != " Today I plan.")
    }

    @Test func freshTailAnchorsAtEndOfWarpBuffer() {
        // After a fresh tail, the next dictation in a Warp-shaped buffer
        // anchors at the end again, so the join guard can read the field.
        let value = "$ x\nYesterday I went to the store and bought bananas. Today I plan."
        let (c, p) = InsertContext.resolve(snapshot: FieldSnapshot(value: value, role: "AXTextArea"),
                                           memoryTail: "Today I plan.", pid: 1, bundleID: nil,
                                           engine: nil, secureInput: false)
        #expect(p == "anchoredValue.end")
        #expect(c.before?.hasSuffix("Today I plan.") == true)
    }

    @Test func logLineHasNoText() {
        let v = CrossDictationJoin.Verdict.eligible(mark: ".", previousBody: "secret words")
        let line = CrossDictationJoin.logLine(verdict: v, gap: 3.25, decision: .continuation)
        #expect(line == "xjoin=continue gap=3.2" || line == "xjoin=continue gap=3.3")
        #expect(!line.contains("secret"))
        #expect(CrossDictationJoin.logLine(verdict: .ineligible(.edited), gap: nil, decision: nil) == "xjoin=skip reason=edited gap=-")
    }
}
