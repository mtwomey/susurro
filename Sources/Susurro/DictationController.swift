import AppKit
import Carbon
import SusurroCore

/// Transcribe one dictation (push-to-talk release, hands-free chunk, dev
/// feed) and insert it — the F1 hotspot, moved out of AppDelegate (R4) with
/// the join state it owns. Runs inside InsertionQueue jobs.
@MainActor
final class DictationController {
    // Cancel (Esc) moves the gate on: queued chunks are dropped, and a chunk
    // already mid-transcription is dropped at insert time (BEA-663, F2).
    var gate = SessionGate()
    // Hands-free joins (BEA-657): each chunk's final end mark is held back and
    // decided from a joint transcript across the pause when the next chunk lands.
    var joiner = HeldMarkJoiner()
    var prevChunk: HFChunk?       // audio of the chunk whose mark is held
    /// Cross-dictation joins (BEA-677): the previous push-to-talk insertion
    /// and its audio, kept so the next dictation can decide its full stop.
    private var xPrev: (record: CrossDictationJoin.Previous, samples: [Float], lastSpeech: Int)?
    /// Latch (BEA-691): a latched chunk could not be delivered. The app
    /// copies `text`, shows the pill, and ends latch (stays hands-free).
    /// The report carries everything undelivered so far (clipboard text) and
    /// whether this failure is the one that ended the latch (pill once).
    var onLatchFailure: ((_ report: LatchSession.Report, _ pin: LatchPin) -> Void)?

    // Streaming PoC (BEA-941 phase 3b, experimental toggle): the typist for
    // the hands-free chunk being spoken, and a shown mark the stream retracted
    // at its start (early continuation decision). nil = nothing streamed.
    private(set) var stream: StreamingTypist?
    private var streamDecision: HandsFreeJoin.Decision?
    private var streamRetractedMark: Character?
    private var streamBlocked = false

    func resetStream() {
        stream = nil; streamDecision = nil; streamRetractedMark = nil; streamBlocked = false
    }

    /// Text before the caret from a readable AX snapshot; nil when unreadable,
    /// secure or a selection is active (streaming then stays off).
    nonisolated static func textBeforeCursor(_ s: FieldSnapshot?) -> String? {
        guard let s, !s.secure else { return nil }
        if let m = s.markerBefore { return m }
        guard let v = s.value, let sel = s.selection, sel.length == 0 else { return nil }
        let ns = v as NSString
        guard sel.location <= ns.length else { return nil }
        return ns.substring(to: sel.location)
    }

    /// One streaming preview of the chunk being spoken (runs as an insertion
    /// queue job, so never between a chunk and its commit). Types only words
    /// two previews agree on, only into a readable field whose text before the
    /// caret still ends with the span already streamed.
    func streamPreview(_ partial: HFChunk, pid: pid_t, bundleID: String?, hfToken: Int) async {
        guard settings.streamWhileSpeaking, settings.smartSpacingEnabled, !streamBlocked,
              !IsSecureEventInputEnabled(), let lease = engine() else { return }
        let engine = lease.engine
        let pipeline = DictationPipeline(engine: engine, postProcessor: postProcessor, cleaner: nil,
                                         formatNumbers: settings.formatNumbers)
        let held = joiner.held, previous = prevChunk, first = stream == nil
        let out: (String, HandsFreeJoin.Decision?)? = await Task.detached(priority: .userInitiated) {
            defer { withExtendedLifetime(lease) {} }
            guard let raw = try? engine.transcribe(samples: partial.samples) else { return nil }
            var decision: HandsFreeJoin.Decision?
            if first, let held, held.shown, let previous {
                let clip = HandsFreeJoin.jointClip(a: previous.samples, aLastSpeechEnd: previous.lastSpeech,
                                                   b: partial.samples, bFirstSpeechStart: partial.firstSpeech)
                if let joint = try? pipeline.jointText(clip) {
                    decision = HandsFreeJoin.decide(previousBody: held.body, jointText: joint)
                }
            }
            return (pipeline.clean(raw), decision)
        }.value
        guard let (text, decision) = out, !text.isEmpty, gate.isCurrent(hfToken),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
        // A held mark that was never shown means an unreadable field: no streaming.
        if let held = joiner.held, !held.shown { return }
        guard let before = Self.textBeforeCursor(await FocusedFieldReader.read(pid: pid, bundleID: bundleID)) else {
            return
        }
        var typist = stream ?? StreamingTypist()
        if first { streamDecision = decision }
        guard before.hasSuffix(typist.streamed) else {
            streamBlocked = true   // cursor moved / field changed: stop streaming this chunk
            Log.handsfree.event("stream guard failed - streaming stopped for this chunk")
            return
        }
        var effBefore = String(before.dropLast(typist.streamed.count))
        var retract = 0
        if typist.streamed.isEmpty, streamRetractedMark == nil, streamDecision == .continuation,
           let held = joiner.held, held.shown, effBefore.last == held.mark {
            effBefore.removeLast(); retract = 1
        }
        let stage = TextHandlingStage.standard(smartSpacing: true, autoCapitalize: postProcessor.autoCapitalizeEnabled)
        let ctx = InsertContext(before: effBefore, source: .accessibility, pid: pid, engine: engine.kind,
                                secureInput: false)
        defer { stream = typist }
        guard let edit = typist.preview(text, render: { stage.apply($0, ctx) }) else { return }
        if retract == 1, let mark = joiner.held?.mark { streamRetractedMark = mark }
        let result = executor.insert(edit.text, deleteBackward: edit.deleteBackward + retract, frontmostPID: pid,
                                     secureInput: false, copyToClipboard: false, position: nil,
                                     continuesTail: true)
        Log.handsfree.event("stream edit typed=\(edit.text.count) deleted=\(edit.deleteBackward + retract) ok=\(result.typed)")
        // Hold the queue until the field shows the edit (live run: a commit's
        // AX read right after a stream edit saw the field without it and the
        // guard failed). Up to ~400 ms.
        let want = typist.streamed
        for _ in 0..<8 {
            try? await Task.sleep(for: .milliseconds(50))
            if let now = Self.textBeforeCursor(await FocusedFieldReader.read(pid: pid, bundleID: bundleID)),
               now.hasSuffix(want) { return }
        }
        Log.handsfree.event("stream edit not visible in the field after 400 ms")
    }

    private enum LatchPlan {
        case insert(text: String, before: String, record: DictationRecord)
        case contextFailed(text: String, failure: LatchFailure, record: DictationRecord)
    }

    private let engine: () -> EngineLease?
    private let cleaner: () -> (any TextCleaning)?
    private let postProcessor: PostProcessor
    private let settings: Settings
    private let executor: InsertExecutor
    private let toast: ToastPanel

    init(engine: @escaping () -> EngineLease?, cleaner: @escaping () -> (any TextCleaning)?,
         postProcessor: PostProcessor, settings: Settings, executor: InsertExecutor, toast: ToastPanel) {
        self.engine = engine
        self.cleaner = cleaner
        self.postProcessor = postProcessor
        self.settings = settings
        self.executor = executor
        self.toast = toast
    }

    /// Transcribe `samples` and insert the result into the focused field.
    /// `expectedPID` (hands-free chunks): if another app is frontmost by the
    /// time the text is ready, it goes to the clipboard instead of being typed
    /// into the wrong app. nil = today's push-to-talk behaviour, unchanged.
    @discardableResult
    func transcribeAndInsert(_ samples: [Float], releasePID: pid_t?, releaseBundleID: String?,
                                     expectedPID: pid_t?, hfChunk: HFChunk? = nil,
                                     hfToken: Int? = nil,
                                     trigger: DictationRecord.Trigger? = nil,
                                     latch: LatchSession? = nil) -> Task<Void, Never>? {
        // The lease pins the engine this dictation started with across a model
        // switch (R8): it finishes on the old engine, which is freed once the
        // last such job ends.
        guard let lease = engine() else { return nil }
        let engine = lease.engine
        // One structured record per dictation (R7, F14): carries no text.
        let baseRecord = DictationRecord(trigger: trigger ?? (hfChunk != nil ? .handsFree : .pushToTalk),
                                         engine: engine.kind, outcome: .empty)
        let postProcessor = postProcessor
        // Transcript side of the dictation (BEA-664, R2): the same pipeline
        // susurro-cli runs, so the eval harness exercises this code.
        let pipeline = DictationPipeline(engine: engine, postProcessor: postProcessor,
                                         cleaner: settings.llmCleanupEnabled ? self.cleaner() : nil,
                                         formatNumbers: settings.formatNumbers)
        // Text handling (BEA-648): read the focused field through
        // Accessibility while the engine transcribes; capped at 250 ms.
        // Smart Spacing is the stage's master toggle — off means no read and
        // the old context-free behaviour (sentence case only).
        var fieldTask: Task<(FieldSnapshot?, Duration), Never>?
        // Latched chunks take their context from the pinned target, never
        // from the frontmost field.
        if latch == nil, settings.smartSpacingEnabled, !IsSecureEventInputEnabled(), let pid = releasePID {
            fieldTask = Task.detached(priority: .userInitiated) {
                let clock = ContinuousClock(), start = clock.now
                let snapshot = await FocusedFieldReader.read(pid: pid, bundleID: releaseBundleID)
                return (snapshot, clock.now - start)
            }
        }
        let pendingFieldRead = fieldTask
        // Latch: read the context at the pin while the chunk transcribes
        // (docs/BRIDGES.md §6), not after. This job runs only after the
        // previous chunk's insert finished, and the session serialises calls.
        let pendingLatchContext: Task<(LatchBridgeReply, Duration), Never>? = latch.map { session in
            Task.detached(priority: .userInitiated) {
                let clock = ContinuousClock(), start = clock.now
                let reply = await session.context()
                return (reply, clock.now - start)
            }
        }
        return Task.detached(priority: .userInitiated) {
            defer { withExtendedLifetime(lease) {} }
            let clock = ContinuousClock()
            var timings = StageTimings()
            let transcript: String
            var transcriptionFailed = false
            let transcribeStart = clock.now
            do {
                transcript = try engine.transcribe(samples: samples)
            } catch {
                transcriptionFailed = true
                Log.engine.failure("transcription failed: \(error)")
                await MainActor.run { [weak self] in
                    self?.toast.show("Transcription failed — see log")
                }
                transcript = ""
            }
            timings.transcribe = clock.now - transcribeStart
            let raw = TranscriptFilter.stripHallucinations(transcript, engine: engine.kind)
            // Sentence case is deferred to the pre-insert stage, which can see
            // what precedes the cursor.
            let cleaned = await pipeline.cleanDictation(transcript)
            Log.transcript(raw: raw, cleaned: cleaned)
            // Latch: context at the pin (off the main actor; socket/CLI trip).
            let latchContextResult = await pendingLatchContext?.value
            let latchContext = latchContextResult?.0
            let fieldResult = await pendingFieldRead?.value
            let fieldRead = fieldResult?.0
            // Context-read time: the AX field read, or the latch pin's context read.
            timings.axRead = fieldResult?.1 ?? latchContextResult?.1
            let autoCapitalize = postProcessor.autoCapitalizeEnabled
            // Hands-free joins (BEA-657): hold this chunk's final mark; if the
            // previous chunk's mark is held, decide it from a joint transcript.
            var hfStep: DictationPipeline.HandsFreeStep?
            if let hfChunk, !cleaned.isEmpty {
                let step = await MainActor.run { [weak self] () -> (HeldMarkJoiner.Plan, HFChunk?)? in
                    // Cancelled while this chunk was transcribing: leave the
                    // joiner alone (it may already belong to a new session).
                    guard let self, self.gate.isCurrent(hfToken) else { return nil }
                    let previous = self.prevChunk
                    let plan = self.joiner.accept(cleaned, pid: expectedPID)
                    self.prevChunk = hfChunk
                    return (plan, previous)
                }
                if let step {
                    var jointTime: Duration?
                    hfStep = try? pipeline.handsFreeStep(step.0, previous: step.1, current: hfChunk,
                                                         jointSeconds: &jointTime, failedJointAsEmpty: true)
                    if let jointTime { timings.joinTranscribe = jointTime }
                    if case .joined(let held, let decision, _, _)? = hfStep {
                        Log.handsfree.event("join decision=\(decision) held=\(held.mark)")
                    }
                }
            }
            let processed = hfStep?.pieceText(cleaned: cleaned) ?? cleaned
            // Cross-dictation join (BEA-677): a separate dictation right after
            // Susurro's previous one. Decide the previous full stop from a
            // joint clip now; the field guards run before insertion.
            let startedAt = Date().addingTimeInterval(-Double(samples.count) / 16_000)
            var xDecision: HandsFreeJoin.Decision?
            if hfChunk == nil, !processed.isEmpty {
                let prev = await MainActor.run { [weak self] in self?.xPrev }
                var jointTime: Duration?
                xDecision = try? pipeline.crossDecision(
                    previous: prev?.record,
                    previousAudio: prev.map { .init(samples: $0.samples, firstSpeech: 0, lastSpeech: $0.lastSpeech) },
                    samples: samples, pid: releasePID, startedAt: startedAt,
                    jointSeconds: &jointTime, failedJointAsEmpty: true)
                if let jointTime { timings.joinTranscribe = jointTime }
            }
            let crossDecision = xDecision
            let join = InsertPlan.Join(hfStep)
            let joinText = join.joinedText
            let isHandsFree = hfChunk != nil
            var started = baseRecord
            started.timings = timings
            started.transcriptionFailed = transcriptionFailed
            started.app = releaseBundleID
            let recordBase = started
            if let latch {
                // Latch (BEA-691): plan on the main actor, insert through the
                // bridge off it (socket/CLI round trip), report on it again.
                // Still one queue job, so chunks land strictly in order.
                let planned = await MainActor.run { [weak self] () -> LatchPlan? in
                    guard let self else { return nil }
                    var record = recordBase
                    guard self.gate.isCurrent(hfToken) else {
                        record.outcome = .dropped
                        record.emit()
                        return nil
                    }
                    guard !processed.isEmpty || joinText != nil else {
                        record.outcome = .empty
                        record.emit()
                        return nil
                    }
                    return self.planLatched(processed: processed, join: join, latch: latch,
                                            contextReply: latchContext ?? .unavailable,
                                            engine: engine.kind, autoCapitalize: autoCapitalize,
                                            startedAt: startedAt, record: record)
                }
                switch planned {
                case nil:
                    return
                case .contextFailed(let text, let failure, let record)?:
                    let report = await latch.fail(text, because: failure)
                    await MainActor.run { [weak self] in
                        self?.completeLatched(report, text: text, pin: latch.pin, record: record)
                    }
                case .insert(let text, let before, let record)?:
                    let report = await latch.deliver(text, contextBefore: before)
                    await MainActor.run { [weak self] in
                        self?.completeLatched(report, text: text, pin: latch.pin, record: record)
                    }
                }
                return
            }
            await MainActor.run { [weak self] in
                guard let self else { return }
                var record = recordBase
                guard self.gate.isCurrent(hfToken) else {
                    Log.handsfree.event("chunk dropped — session cancelled during transcription")
                    record.outcome = .dropped
                    record.emit()
                    return
                }
                guard !processed.isEmpty || joinText != nil else {
                    record.outcome = .empty
                    record.emit()
                    return
                }
                // Secure input (password fields) silently blocks synthetic typing —
                // in that case copy regardless of the setting so the words aren't lost.
                let secureInputActive = IsSecureEventInputEnabled()
                let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
                if let expectedPID, frontmostPID != expectedPID {
                    // Hands-free chunk finished after an app switch: never type
                    // it somewhere the user didn't dictate into.
                    // A held mark travels with the copied words, never lost.
                    // (A mark already shown in the old field stays there.)
                    let copied = InsertPlan.appSwitchClipboardText(processed: processed, join: join)
                    let message = self.executor.copyAfterAppSwitch(copied)
                    self.joiner.discard()
                    self.toast.show(message)
                    Log.handsfree.event("chunk after app switch -> clipboard")
                    record.outcome = .clipboardAppSwitch
                    record.emit()
                    return
                }
                // Pre-insert text-handling stage (docs/TEXT_HANDLING_FINDINGS.md):
                // Accessibility read of the focused field, self-tracked memory as
                // the fallback, unknown = empty field. The AX read only counts if
                // the same app is still frontmost. Field text is never logged.
                var context: InsertContext
                var provider = "off"
                if self.settings.smartSpacingEnabled {
                    let sameApp = frontmostPID != nil && frontmostPID == releasePID
                    let resolved = InsertContext.resolve(
                        snapshot: sameApp ? fieldRead : nil,
                        memory: frontmostPID.flatMap { self.executor.memory.insertionIfStillFocused(pid: $0) },
                        pid: frontmostPID, bundleID: releaseBundleID, engine: engine.kind,
                        secureInput: secureInputActive)
                    context = resolved.0
                    provider = resolved.1
                } else {
                    context = InsertContext(before: nil, source: .none, pid: frontmostPID,
                                            engine: engine.kind, secureInput: secureInputActive)
                }
                // Streaming PoC (BEA-941): plan against the field as if nothing
                // was streamed, then reconcile with what is physically there.
                var streamSpan: (physical: String, base: String)?
                var streamFallback: String?
                if isHandsFree, let typist = self.stream, !typist.streamed.isEmpty {
                    if let physical = context.before, physical.hasSuffix(typist.streamed) {
                        var base = String(physical.dropLast(typist.streamed.count))
                        if let mark = self.streamRetractedMark { base.append(mark) }
                        context.before = base
                        streamSpan = (physical, base)
                    } else {
                        streamFallback = typist.streamed
                        Log.handsfree.event("stream commit guard failed - typing the rest fresh")
                    }
                }
                if isHandsFree { self.resetStream() }
                let stage = TextHandlingStage.standard(smartSpacing: self.settings.smartSpacingEnabled,
                                                       autoCapitalize: autoCapitalize)
                // The insert decisions are pure (SusurroCore InsertPlan,
                // BEA-664); this block only gathers facts and carries them out.
                let plan = InsertPlan.make(
                    processed: processed, join: join, isHandsFree: isHandsFree,
                    expectedPID: expectedPID, frontmostPID: frontmostPID,
                    context: context, stage: stage, secureInput: secureInputActive,
                    heldMark: self.joiner.held?.mark,
                    cross: self.xPrev.map { ($0.record, crossDecision) },
                    startedAt: startedAt, fieldValue: fieldRead?.value)
                plan.notes.forEach { Log.textHandling.event($0) }
                guard case .insert(var text, var deleteCount) = plan.action else {
                    record.outcome = .notInserted
                    record.emit()
                    return
                }
                if let span = streamSpan {
                    let edit = StreamingTypist.reconcile(physicalBefore: span.physical, base: span.base,
                                                         deleteCount: deleteCount, text: text)
                    if edit.deleteBackward > 0 { Log.handsfree.event("stream correction deleted=\(edit.deleteBackward)") }
                    text = edit.text; deleteCount = edit.deleteBackward
                } else if let streamed = streamFallback {
                    // Cursor moved after streaming: don't retype the streamed words.
                    let core = streamed.trimmingCharacters(in: .whitespaces)
                    if let r = text.range(of: core, options: [.caseInsensitive]),
                       text.distance(from: text.startIndex, to: r.lowerBound) <= 3 {
                        text = String(text[r.upperBound...]); deleteCount = 0
                    }
                }
                let showingMark = plan.markShown
                // Logged once per dictation, after insertion, with per-stage
                // timings (BEA-663, F8). Numbers only — never field text.
                record.source = context.source
                record.provider = provider
                record.ax = fieldRead?.detail ?? (pendingFieldRead == nil ? "notRead" : "timeout")
                record.sameApp = frontmostPID == releasePID
                record.cross = plan.crossLog
                guard !text.isEmpty else {
                    record.outcome = .nothingToType
                    record.emit()
                    TextHandlingLog.record(record)
                    return
                }
                // Where the insertion ends inside a cursorless value, so the
                // next anchored lookup can tell repeated phrases apart.
                var position: ValuePosition?
                if context.source == .anchoredValue, let before = context.before,
                   let value = fieldRead?.value {
                    position = ValuePosition.afterInsertion(before: before, value: value, typed: text,
                                                            deletedBackward: deleteCount)
                }
                // Unknown context (source none): what preceded this insertion
                // is not known, so the remembered tail starts fresh instead of
                // gluing onto a tail the user may have deleted (BEA-677).
                let result = self.executor.insert(
                    text, deleteBackward: deleteCount, frontmostPID: frontmostPID,
                    secureInput: secureInputActive, copyToClipboard: self.settings.copyToClipboard,
                    position: position, continuesTail: context.source != .none)
                if deleteCount > 0, frontmostPID != nil { Log.handsfree.event("retracted shown mark") }
                record.timings.insert = result.insertDuration
                record.outcome = .inserted
                record.emit()
                TextHandlingLog.record(record)
                if showingMark && result.typed { self.joiner.markShown() }
                if result.recorded, !isHandsFree, let frontmostPID,
                   let bounds = CrossDictationJoin.speechBounds(samples) {
                    let record = CrossDictationJoin.Previous(typed: text, pid: frontmostPID, fieldID: nil,
                                                             endedAt: Date(), position: position)
                    self.xPrev = (record, samples, bounds.last)
                } else {
                    self.xPrev = nil
                }
                if let toast = result.toast { self.toast.show(toast) }
            }
        }
    }

    /// Latch delivery (BEA-691): plan the piece from the context at the pin,
    /// insert through the target's bridge, verify the read-back. Any failure:
    /// the text goes to the clipboard and latch ends — never another app.
    /// Shown-mark mode is off here (context source is not "readable"), so a
    /// held end mark is only ever appended, never retracted with Backspace.
    /// Returns (text to insert, context before, record), or nil when there
    /// is nothing to insert or the target already failed (handled here).
    private func planLatched(processed: String, join: InsertPlan.Join, latch: LatchSession,
                             contextReply: LatchBridgeReply, engine: EngineKind,
                             autoCapitalize: Bool, startedAt: Date,
                             record: DictationRecord) -> LatchPlan? {
        var record = record
        let fallback = InsertPlan.appSwitchClipboardText(processed: processed, join: join)
        if let failure = LatchDelivery.contextFailure(contextReply), case .failed(let why) = failure {
            return .contextFailed(text: fallback, failure: why, record: record)
        }
        guard case .value(let before) = contextReply else { return nil }
        let context = InsertContext(before: before, source: .selfTracked, bundleID: latch.pin.bundleID,
                                    engine: engine)
        let stage = TextHandlingStage.standard(smartSpacing: settings.smartSpacingEnabled,
                                               autoCapitalize: autoCapitalize)
        let plan = InsertPlan.make(processed: processed, join: join, isHandsFree: true,
                                   expectedPID: nil, frontmostPID: nil, context: context, stage: stage,
                                   secureInput: false, heldMark: joiner.held?.mark, cross: nil,
                                   startedAt: startedAt, fieldValue: nil)
        guard case .insert(let text, _) = plan.action, !text.isEmpty else {
            record.outcome = .nothingToType
            record.emit()
            return nil
        }
        return .insert(text: text, before: before, record: record)
    }

    private func completeLatched(_ report: LatchSession.Report, text: String, pin: LatchPin,
                                 record: DictationRecord) {
        var record = record
        if case .failed = report.outcome {
            joiner.discard()
            onLatchFailure?(report, pin)
            record.outcome = .clipboardAppSwitch
        } else {
            record.outcome = .inserted
            Log.handsfree.event("latch chunk delivered (\(text.count) chars)")
        }
        record.emit()
    }

    /// Latch stop: append the held end mark at the pin (never the frontmost app).
    func finishLatched(_ latch: LatchSession) async {
        prevChunk = nil
        guard let mark = joiner.stop() else { return }
        let report = await latch.deliver(String(mark))
        if case .failed = report.outcome { onLatchFailure?(report, latch.pin) }
    }
}
