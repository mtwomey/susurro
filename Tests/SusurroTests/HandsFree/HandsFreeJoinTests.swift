import Testing
@testable import SusurroCore

struct HandsFreeJoinTests {
    // MARK: holdMark

    @Test(arguments: [
        ("So I was thinking that we should probably.", "So I was thinking that we should probably", "."),
        ("Are you coming? ", "Are you coming", "?"),
        ("Great!", "Great", "!"),
        // No mark, or an ellipsis / lone mark / mid-text mark: nothing is held.
        ("no mark here", "no mark here", nil),
        ("Wait...", "Wait...", nil),
        (".", ".", nil),
        ("Mid. sentence, then text", "Mid. sentence, then text", nil),
    ] as [(chunk: String, body: String, mark: Character?)])
    func holdMark(_ c: (chunk: String, body: String, mark: Character?)) {
        #expect(HandsFreeJoin.holdMark(c.chunk) == (c.body, c.mark))
    }

    // MARK: decide

    static let decideCases: [(previousBody: String, jointText: String, decision: HandsFreeJoin.Decision)] = [
        // No mark at the join: continuation.
        ("So I was thinking that we should probably",
         "So, I was thinking that we should probably move the deploy to Thursday.", .continuation),
        // A mark at the join: sentence break.
        ("Yes, that works for me", "Yes, that works for me. Send it to the team tomorrow morning.", .sentenceBreak),
        ("Are you free", "are you free? I need help", .sentenceBreak),
        // The joint clip began mid-word (inside "thinking", "probably").
        ("I was thinking", "king, we should go now.", .continuation),
        ("we should probably", "bably move it.", .continuation),
        // The joint transcript changed an earlier word; the last two still match.
        ("the deploy to Thursday", "a deploy to Thursday. Then we ship.", .sentenceBreak),
        // Ending not found.
        ("completely different words", "nothing in common here.", .unmatched),
        ("", "x", .unmatched),
        // A's ending is the last thing in the joint text: no evidence about B.
        ("we should go", "we should go.", .unmatched),
        // Case- and punctuation-insensitive matching.
        ("Meet at 3:30 p.m", "meet at 3:30 p.m. Bring the slides.", .sentenceBreak),
        // An abbreviation before a lower-case word is a continuation.
        ("The meeting is at 3:30 p.m", "The meeting is at 3:30 p.m. on January 22nd.", .continuation),
    ]

    @Test(arguments: decideCases)
    func decide(_ c: (previousBody: String, jointText: String, decision: HandsFreeJoin.Decision)) {
        #expect(HandsFreeJoin.decide(previousBody: c.previousBody, jointText: c.jointText) == c.decision)
    }

    /// Board repro: "Yesterday I went to the store. And bought bananas."
    /// split mid-sentence, then a real sentence break.
    @Test func boardRepro() {
        let d = HandsFreeJoin.decide(previousBody: "Yesterday I went to the store",
                                     jointText: "went to the store and bought bananas.")
        #expect(d == .continuation)
        let d2 = HandsFreeJoin.decide(previousBody: "And bought bananas",
                                      jointText: "and bought bananas. Today I plan.")
        #expect(d2 == .sentenceBreak)
    }

    @Test func cursorMovedFallback() {
        #expect(HandsFreeJoin.isInPlace(before: nil, previousBody: "we should probably"))
        #expect(HandsFreeJoin.isInPlace(before: "Hi. So we should probably", previousBody: "we should probably"))
        #expect(HandsFreeJoin.isInPlace(before: "so we should Probably ", previousBody: "we should probably"))
        #expect(!HandsFreeJoin.isInPlace(before: "Dear Sam,", previousBody: "we should probably"))
        #expect(!HandsFreeJoin.isInPlace(before: "", previousBody: "we should probably"))
    }

    @Test func trimsLongLeadingPause() {
        // 15 s of silence before speech at 16 kHz: keep 1.5 s of lead-in.
        #expect(HandsFreeJoin.trimmedStart(chunkStart: 1000, firstSpeech: 1000 + 240_000) == 1000 + 240_000 - 24_000)
        // Ordinary pause (2.5 s lead-in): untouched.
        #expect(HandsFreeJoin.trimmedStart(chunkStart: 1000, firstSpeech: 1000 + 40_000) == 1000)
        #expect(HandsFreeJoin.trimmedStart(chunkStart: 1000, firstSpeech: nil) == 1000)
    }

    // MARK: shown-mark mode

    @Test func canRetractOnlyOurMarkRightBeforeCursor() {
        #expect(HandsFreeJoin.canRetract(before: "Hi. So we should probably.", mark: ".", previousBody: "So we should probably"))
        #expect(HandsFreeJoin.canRetract(before: "we should Probably?", mark: "?", previousBody: "we should probably"))
        // Unreadable field: never delete blind.
        #expect(!HandsFreeJoin.canRetract(before: nil, mark: ".", previousBody: "we should probably"))
        // User typed a space / more text / moved the cursor: leave it.
        #expect(!HandsFreeJoin.canRetract(before: "we should probably. ", mark: ".", previousBody: "we should probably"))
        #expect(!HandsFreeJoin.canRetract(before: "we should probably", mark: ".", previousBody: "we should probably"))
        #expect(!HandsFreeJoin.canRetract(before: "Dear Sam.", mark: ".", previousBody: "we should probably"))
        // A different mark than the one we typed.
        #expect(!HandsFreeJoin.canRetract(before: "we should probably!", mark: ".", previousBody: "we should probably"))
    }

    @Test func joinedAfterShownMark() {
        #expect(HandsFreeJoin.joinedAfterShown(decision: .continuation, next: "Move the deploy") == (1, " move the deploy"))
        #expect(HandsFreeJoin.joinedAfterShown(decision: .continuation, next: "I think so") == (1, " I think so"))
        #expect(HandsFreeJoin.joinedAfterShown(decision: .sentenceBreak, next: "Send it") == (0, " Send it"))
        #expect(HandsFreeJoin.joinedAfterShown(decision: .unmatched, next: "Send it") == (0, " Send it"))
    }

    @Test func shownMarkIsNotRetypedAtStop() {
        var j = HeldMarkJoiner()
        _ = j.accept("Done.", pid: 1)
        j.markShown()
        #expect(j.held?.shown == true)
        #expect(j.stop() == nil)
        // Next piece after a shown mark still needs a join, and reports it shown.
        _ = j.accept("First.", pid: 1)
        j.markShown()
        guard case .needsJoin(let held, _) = j.accept("second.", pid: 1) else { Issue.record("expected join"); return }
        #expect(held.shown)
        #expect(j.held?.shown == false) // the new piece's mark isn't shown yet
    }

    // MARK: joined

    static let joinedCases: [(mark: Character, decision: HandsFreeJoin.Decision, next: String, joined: String)] = [
        (".", .sentenceBreak, "Send it to the team", ". Send it to the team"),
        (".", .unmatched, "Send it", ". Send it"),
        (".", .continuation, "Move the deploy", " move the deploy"),
        ("?", .continuation, "I think so", " I think so"),
        (".", .continuation, "NASA said so", " NASA said so"),
        (".", .continuation, "I'm going", " I'm going"),
        (".", .continuation, "Move the deploy to Thursday", " move the deploy to Thursday"),
        (".", .sentenceBreak, "Move the deploy to Thursday", ". Move the deploy to Thursday"),
        (".", .unmatched, "Move the deploy to Thursday", ". Move the deploy to Thursday"),
    ]

    /// The joined text, and the words never change: only boundary
    /// punctuation and first-letter case may differ.
    @Test(arguments: joinedCases)
    func joinedText(_ c: (mark: Character, decision: HandsFreeJoin.Decision, next: String, joined: String)) {
        let out = HandsFreeJoin.joined(mark: c.mark, decision: c.decision, next: c.next)
        #expect(out == c.joined)
        func words(_ s: String) -> [String] {
            s.split(separator: " ").map { $0.lowercased().filter(\.isLetter) }.filter { !$0.isEmpty }
        }
        #expect(words(out) == words(c.next))
    }

    // MARK: jointClip

    @Test func jointClipUsesSpeechTailRealPauseAndB() {
        let sr = 100 // tiny rate for readable indices
        let a = [Float](repeating: 1, count: 500) + [Float](repeating: 0, count: 50)  // speech 0..<500, silence after
        let b = [Float](repeating: 0, count: 50) + [Float](repeating: 2, count: 200)
        let clip = HandsFreeJoin.jointClip(a: a, aLastSpeechEnd: 500, b: b, bFirstSpeechStart: 50,
                                           sampleRate: sr, tailSeconds: 3, maxPause: 2)
        #expect(clip.count == 300 + 100 + 200)
        #expect(clip.prefix(300).allSatisfy { $0 == 1 })
        #expect(clip[300..<400].allSatisfy { $0 == 0 })
        #expect(clip.suffix(200).allSatisfy { $0 == 2 })
    }

    @Test func jointClipCapsLongPause() {
        let sr = 100
        let a = [Float](repeating: 1, count: 100) + [Float](repeating: 0, count: 300)
        let b = [Float](repeating: 0, count: 300) + [Float](repeating: 2, count: 10)
        let clip = HandsFreeJoin.jointClip(a: a, aLastSpeechEnd: 100, b: b, bFirstSpeechStart: 300,
                                           sampleRate: sr, maxPause: 2)
        #expect(clip.count == 100 + 200 + 10)
    }

    // MARK: HeldMarkJoiner state machine

    @Test func firstChunkIsFreshAndHoldsMark() {
        var j = HeldMarkJoiner()
        #expect(j.accept("So I was thinking that we should probably.", pid: 1) == .fresh(text: "So I was thinking that we should probably"))
        #expect(j.held?.mark == ".")
    }

    @Test func secondChunkNeedsJoinAndHoldsItsOwnMark() {
        var j = HeldMarkJoiner()
        _ = j.accept("Yes, that works for me.", pid: 1)
        let plan = j.accept("Send it to the team tomorrow morning.", pid: 1)
        guard case .needsJoin(let held, let next) = plan else { Issue.record("expected join"); return }
        #expect(held.mark == "." && held.body == "Yes, that works for me")
        #expect(next == "Send it to the team tomorrow morning")
        #expect(j.held?.mark == ".")
        #expect(j.resolve(previous: held, decision: .sentenceBreak, next: next) == ". Send it to the team tomorrow morning")
    }

    @Test func chunkWithoutMarkClearsHold() {
        var j = HeldMarkJoiner()
        _ = j.accept("first.", pid: 1)
        _ = j.accept("second without mark", pid: 1)
        #expect(j.held == nil)
        #expect(j.accept("third.", pid: 1) == .fresh(text: "third"))
    }

    @Test func stopTypesHeldMarkDiscardDropsIt() {
        var j = HeldMarkJoiner()
        _ = j.accept("Done?", pid: 1)
        #expect(j.stop() == "?")
        #expect(j.stop() == nil)
        _ = j.accept("Again.", pid: 1)
        j.discard()
        #expect(j.held == nil && j.stop() == nil)
    }

    @Test func appSwitchNeverJoins() {
        var j = HeldMarkJoiner()
        _ = j.accept("In Slack.", pid: 1)
        // A different app: no join; B is a fresh dictation (caller flushes the mark first).
        #expect(j.accept("In Mail.", pid: 2) == .fresh(text: "In Mail"))
    }

    @Test func flushReleasesMark() {
        var j = HeldMarkJoiner()
        _ = j.accept("Cursor moved.", pid: 1)
        #expect(j.flush() == ".")
        #expect(j.held == nil)
    }
}
