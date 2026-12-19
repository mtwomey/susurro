import Foundation
import Testing
@testable import SusurroCore

@Suite struct DictationMemoryTests {
    @Test func recordedTailReturnedForSamePID() {
        var memory = DictationMemory()
        memory.recordTyped("Hello there.", intoPID: 123)
        #expect(memory.tailIfStillFocused(pid: 123) == "Hello there.")
    }

    enum Step: Sendable { case record(String, pid: pid_t), clear }

    /// No tail: fresh memory, a different app, or after clear().
    @Test(arguments: [
        ([Step](), pid_t(123)),
        ([.record("Hello there.", pid: 123)], 456),
        ([.record("Hello there.", pid: 123), .clear], 123),
    ] as [([Step], pid_t)])
    func noTail(_ steps: [Step], askedFor pid: pid_t) {
        var memory = DictationMemory()
        for step in steps {
            switch step {
            case .record(let text, let p): memory.recordTyped(text, intoPID: p)
            case .clear: memory.clear()
            }
        }
        #expect(memory.tailIfStillFocused(pid: pid) == nil)
    }

    @Test func recordingAgainOverwritesPreviousPID() {
        var memory = DictationMemory()
        memory.recordTyped("First one.", intoPID: 1)
        memory.recordTyped("Second one", intoPID: 2)
        #expect(memory.tailIfStillFocused(pid: 1) == nil)
        #expect(memory.tailIfStillFocused(pid: 2) == "Second one")
    }

    @Test func tailIsCappedAndContinuesAcrossDictationsInSameApp() {
        var memory = DictationMemory()
        memory.recordTyped("This is a fairly long sentence.", intoPID: 7)
        memory.recordTyped(" ok", intoPID: 7)
        #expect(memory.tailIfStillFocused(pid: 7) == "y long sentence. ok".suffix(16).description)
    }

    /// A retracted shown mark (BEA-657) leaves the tail without it; a delete
    /// reported for another app leaves the tail alone.
    @Test func memoryForgetsRetractedMark() {
        var m = DictationMemory()
        m.recordTyped("we should probably.", intoPID: 7)
        m.recordDeletedBackward(1, inPID: 7)
        #expect(m.tailIfStillFocused(pid: 7) == "should probably")
        m.recordDeletedBackward(1, inPID: 8) // other app: untouched
        #expect(m.tailIfStillFocused(pid: 7) == "should probably")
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
        #expect(glued.tailIfStillFocused(pid: 1) == "ride. Today I plan.".suffix(16).description)
    }

    /// recordDeletedBackward shrinks the remembered position with the tail,
    /// ignores a zero count, and never goes below zero.
    @Test func deletedBackwardMovesPosition() {
        var m = DictationMemory()
        m.recordTyped("abc.", intoPID: 1, position: ValuePosition(caretOffset: 10, valueLength: 12))
        m.recordDeletedBackward(0, inPID: 1)
        #expect(m.insertionIfStillFocused(pid: 1)
                == RememberedInsertion(tail: "abc.", position: ValuePosition(caretOffset: 10, valueLength: 12)))
        m.recordDeletedBackward(1, inPID: 1)
        #expect(m.insertionIfStillFocused(pid: 1)
                == RememberedInsertion(tail: "abc", position: ValuePosition(caretOffset: 9, valueLength: 11)))
        m.recordDeletedBackward(20, inPID: 1)
        #expect(m.insertionIfStillFocused(pid: 1)
                == RememberedInsertion(tail: "", position: ValuePosition(caretOffset: 0, valueLength: 0)))
        var fresh = DictationMemory()
        fresh.recordDeletedBackward(1, inPID: 1)   // nothing remembered: still nothing
        #expect(fresh.insertionIfStillFocused(pid: 1) == nil)
    }
}
