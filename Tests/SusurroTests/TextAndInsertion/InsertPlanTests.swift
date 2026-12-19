import Foundation
import Testing
@testable import SusurroCore

struct InsertPlanTests {
    private let stage = TextHandlingStage.standard(smartSpacing: true, autoCapitalize: true)
    private let now = Date(timeIntervalSince1970: 1_000)

    @Test func appSwitchCopiesWithHeldMark() {
        let join = InsertPlan.Join(joinedText: ". Next part", previousBody: "First", previousShown: false,
                                   previousMark: ".", decision: .sentenceBreak)
        let plan = InsertPlan.make(processed: "Next part", join: join, isHandsFree: true, expectedPID: 1, frontmostPID: 2,
                                   context: InsertContext(before: nil, source: .none), stage: stage, secureInput: false,
                                   heldMark: nil, cross: nil, startedAt: now, fieldValue: nil)
        #expect(plan.action == .clipboardAfterAppSwitch(text: ". Next part"))
        #expect(InsertPlan.appSwitchClipboardText(processed: "Next part",
                                                  join: .init(joinedText: ". Next part", previousShown: true)) == "Next part")
    }

    @Test func plainDictationGoesThroughTextStage() {
        let ctx = InsertContext(before: "Hello there.", after: "", source: .accessibility)
        let plan = InsertPlan.make(processed: "general kenobi", join: .init(), isHandsFree: false, expectedPID: nil,
                                   frontmostPID: 1, context: ctx, stage: stage, secureInput: false,
                                   heldMark: nil, cross: nil, startedAt: now, fieldValue: nil)
        #expect(plan.action == .insert(text: stage.apply("general kenobi", ctx), deleteBackward: 0))
        #expect(!plan.markShown && plan.crossLog.isEmpty)
    }

    @Test func handsFreeJoinInPlaceAndMovedCursor() {
        let join = InsertPlan.Join(joinedText: " move it", previousBody: "we should", previousShown: false,
                                   previousMark: ".", decision: .continuation)
        let inPlace = InsertPlan.make(processed: "Move it", join: join, isHandsFree: true, expectedPID: 1, frontmostPID: 1,
                                      context: InsertContext(before: nil, source: .none), stage: stage, secureInput: false,
                                      heldMark: nil, cross: nil, startedAt: now, fieldValue: nil)
        #expect(inPlace.action == .insert(text: " move it", deleteBackward: 0))
        let moved = InsertPlan.make(processed: "Move it", join: join, isHandsFree: true, expectedPID: 1, frontmostPID: 1,
                                    context: InsertContext(before: "something else", after: "", source: .accessibility),
                                    stage: stage, secureInput: false, heldMark: ".", cross: nil, startedAt: now, fieldValue: nil)
        #expect(moved.notes == ["handsfree: cursor moved, join skipped"])
        // Readable field: this piece's own held mark is shown.
        #expect(moved.markShown)
        if case .insert(let text, _) = moved.action { #expect(text.hasSuffix(".")) }
    }

    // MARK: shown-mark retract (BEA-657 follow-up)

    private let shownJoin = InsertPlan.Join(joinedText: " move it", previousBody: "we should probably",
                                            previousShown: true, previousMark: ".", decision: .continuation)

    private func handsFree(_ join: InsertPlan.Join, _ context: InsertContext, secureInput: Bool = false,
                           heldMark: Character? = nil) -> InsertPlan {
        InsertPlan.make(processed: "Move it", join: join, isHandsFree: true, expectedPID: 1, frontmostPID: 1,
                        context: context, stage: stage, secureInput: secureInput, heldMark: heldMark,
                        cross: nil, startedAt: now, fieldValue: nil)
    }

    @Test func shownMarkRightBeforeCursorIsRetracted() {
        let ctx = InsertContext(before: "Hi. we should probably.", after: "", source: .accessibility)
        let plan = handsFree(shownJoin, ctx)
        #expect(plan.action == .insert(text: " move it", deleteBackward: 1))
        #expect(plan.notes.isEmpty && !plan.markShown)
        // This piece's own mark is shown after the joined words.
        let withMark = handsFree(shownJoin, ctx, heldMark: "?")
        #expect(withMark.action == .insert(text: " move it?", deleteBackward: 1))
        #expect(withMark.markShown)
        // A sentence break keeps the shown mark: no Backspace.
        var brk = shownJoin
        brk.decision = .sentenceBreak
        #expect(handsFree(brk, ctx).action == .insert(text: " Move it", deleteBackward: 0))
    }

    /// The shown mark is never deleted blind: moved cursor, a different mark,
    /// an unreadable field, or Secure Input all type the piece fresh.
    @Test(arguments: [
        (InsertContext(before: "Dear Sam.", after: "", source: .accessibility), false),
        (InsertContext(before: "we should probably!", after: "", source: .accessibility), false),
        (InsertContext(before: "we should probably.", source: .selfTracked), false),
        (InsertContext(before: nil, source: .none), false),
        (InsertContext(before: "we should probably.", after: "", source: .accessibility), true),
    ] as [(InsertContext, Bool)])
    func shownMarkNotInPlaceSkipsJoin(_ ctx: InsertContext, _ secureInput: Bool) {
        let plan = handsFree(shownJoin, ctx, secureInput: secureInput)
        #expect(plan.notes == ["handsfree: shown mark not in place, join skipped"])
        #expect(plan.action == .insert(text: stage.apply("Move it", ctx), deleteBackward: 0))
    }

    // MARK: cross-dictation joins (push-to-talk)

    private let previous = CrossDictationJoin.Previous(typed: "Yesterday I went to the store.", pid: 42,
                                                       fieldID: nil, endedAt: Date(timeIntervalSince1970: 998),
                                                       position: nil)

    private func ptt(_ ctx: InsertContext, decision: HandsFreeJoin.Decision?, isHandsFree: Bool = false,
                     join: InsertPlan.Join = .init(), fieldValue: String? = nil) -> InsertPlan {
        InsertPlan.make(processed: "And bought bananas.", join: join, isHandsFree: isHandsFree,
                        expectedPID: isHandsFree ? 42 : nil, frontmostPID: 42, context: ctx, stage: stage,
                        secureInput: false, heldMark: nil, cross: (previous, decision), startedAt: now,
                        fieldValue: fieldValue)
    }

    private let untouched = InsertContext(before: "Notes: Yesterday I went to the store.", after: "",
                                          source: .accessibility)

    @Test func crossJoinContinuationRetractsTheFullStop() {
        let plan = ptt(untouched, decision: .continuation)
        #expect(plan.action == .insert(text: " and bought bananas.", deleteBackward: 1))
        #expect(plan.crossLog == " xjoin=continue gap=2.0")
    }

    @Test func crossJoinBreakOrPendingKeepsText() {
        let typed = stage.apply("And bought bananas.", untouched)
        let brk = ptt(untouched, decision: .sentenceBreak)
        #expect(brk.action == .insert(text: typed, deleteBackward: 0))
        #expect(brk.crossLog == " xjoin=break gap=2.0")
        let pending = ptt(untouched, decision: nil)
        #expect(pending.action == .insert(text: typed, deleteBackward: 0))
        #expect(pending.crossLog == " xjoin=pending gap=2.0")
    }

    @Test func crossJoinIneligibleIsLoggedNotApplied() {
        let edited = InsertContext(before: "Yesterday I went to the shop.", after: "", source: .accessibility)
        let plan = ptt(edited, decision: .continuation)
        #expect(plan.action == .insert(text: stage.apply("And bought bananas.", edited), deleteBackward: 0))
        #expect(plan.crossLog == " xjoin=skip reason=edited gap=2.0")
        // Unreadable context (memory only) never deletes blind.
        let memory = InsertContext(before: "Yesterday I went to the store.", source: .selfTracked)
        #expect(ptt(memory, decision: .continuation).crossLog == " xjoin=skip reason=unreadable gap=2.0")
    }

    /// Cursorless value (terminals): the position comes from the read value,
    /// so text after the previous insertion counts as a moved cursor.
    @Test func crossJoinAnchoredValueUsesFieldPosition() {
        let before = "Yesterday I went to the store."
        var prev = previous
        prev.position = ValuePosition(caretOffset: (before as NSString).length, valueLength: (before as NSString).length)
        let ctx = InsertContext(before: before, source: .anchoredValue)
        func plan(_ value: String) -> InsertPlan {
            InsertPlan.make(processed: "And bought bananas.", join: .init(), isHandsFree: false, expectedPID: nil,
                            frontmostPID: 42, context: ctx, stage: stage, secureInput: false, heldMark: nil,
                            cross: (prev, .continuation), startedAt: now, fieldValue: value)
        }
        #expect(plan(before).action == .insert(text: " and bought bananas.", deleteBackward: 1))
        #expect(plan(before + "\nmore").crossLog == " xjoin=skip reason=moved gap=2.0")
    }

    @Test func crossJoinNotEvaluatedForHandsFreeOrDecidedJoins() {
        #expect(ptt(untouched, decision: .continuation, isHandsFree: true).crossLog.isEmpty)
        let join = InsertPlan.Join(joinedText: " x", previousBody: "store")
        #expect(ptt(untouched, decision: .continuation, join: join).crossLog.isEmpty)
        // No frontmost app: nothing to check against.
        let noApp = InsertPlan.make(processed: "And bought bananas.", join: .init(), isHandsFree: false,
                                    expectedPID: nil, frontmostPID: nil, context: untouched, stage: stage,
                                    secureInput: false, heldMark: nil, cross: (previous, .continuation),
                                    startedAt: now, fieldValue: nil)
        #expect(noApp.crossLog.isEmpty)
    }

    // MARK: Join from a hands-free step, and the piece text

    @Test func joinFromHandsFreeStep() {
        for step in [nil, .fresh(text: "hi"), .unresolved] as [DictationPipeline.HandsFreeStep?] {
            let j = InsertPlan.Join(step)
            #expect(j.joinedText == nil && j.previousBody == nil && !j.previousShown)
            #expect(j.previousMark == "." && j.decision == .unmatched)
        }
        var held = HeldMarkJoiner.Held(mark: "?", body: "are you free", pid: 1)
        held.shown = true
        let j = InsertPlan.Join(.joined(held: held, decision: .sentenceBreak, next: "I need help", joined: "? I need help"))
        #expect(j.joinedText == "? I need help" && j.previousBody == "are you free")
        #expect(j.previousShown && j.previousMark == "?" && j.decision == .sentenceBreak)
    }

    @Test func pieceTextPerStep() {
        let held = HeldMarkJoiner.Held(mark: ".", body: "a", pid: 1)
        #expect(DictationPipeline.HandsFreeStep.fresh(text: "fresh").pieceText(cleaned: "c") == "fresh")
        #expect(DictationPipeline.HandsFreeStep.joined(held: held, decision: .continuation, next: "next", joined: " next")
                    .pieceText(cleaned: "c") == "next")
        #expect(DictationPipeline.HandsFreeStep.unresolved.pieceText(cleaned: "c") == "c")
    }
}
