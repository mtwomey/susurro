import Foundation

/// The transcript side of a dictation (BEA-664, review R2 / F1, F4):
/// transcribe → TranscriptFilter → PostProcessor → optional LLM cleaner, plus
/// the joint-clip re-transcriptions that decide hands-free and cross-dictation
/// joins. The app (AppDelegate) and susurro-cli both run dictations through
/// this one type, so the CLI's eval output is the app's behaviour by
/// construction, not a hand-kept copy.
///
/// Field context, secure input and the actual typing stay in the app; this
/// type never touches Accessibility, the pasteboard or the main actor.
public struct DictationPipeline: Sendable {
    public let engine: any TranscriptionEngine
    public let postProcessor: PostProcessor
    /// Optional LLM cleanup; applied to a dictation's own text only, never to
    /// joint clips (which are read for punctuation at the join alone).
    public let cleaner: (any TextCleaning)?
    /// The "Format Numbers" toggle (BEA-939). The stage itself only runs for
    /// engines where `NumberFormatting.isDefaultOn` (Cohere today).
    public let formatNumbers: Bool

    public init(engine: any TranscriptionEngine, postProcessor: PostProcessor, cleaner: (any TextCleaning)? = nil,
                formatNumbers: Bool = true) {
        self.engine = engine
        self.postProcessor = postProcessor
        self.cleaner = cleaner
        self.formatNumbers = formatNumbers
    }

    /// TranscriptFilter, then the number-formatting stage.
    func filterAndFormat(_ transcript: String) -> String {
        let filtered = TranscriptFilter.stripHallucinations(transcript, engine: engine.kind)
        return NumberFormatting.apply(filtered, engine: engine.kind, enabled: formatNumbers)
    }

    // MARK: - Text

    /// Engine-aware hallucination filter + PostProcessor rules, without
    /// sentence case (the pre-insert text stage decides case from what
    /// precedes the cursor). Empty after filtering → "".
    public func clean(_ transcript: String) -> String {
        let filtered = filterAndFormat(transcript)
        return filtered.isEmpty ? "" : postProcessor.process(filtered, applySentenceCase: false)
    }

    /// The standalone `--post` form: filter + PostProcessor with sentence
    /// case, as the A/B harness has always printed it.
    public func postProcessed(_ transcript: String) -> String {
        let filtered = filterAndFormat(transcript)
        return filtered.isEmpty ? "" : postProcessor.process(filtered)
    }

    /// `clean` + the optional LLM cleaner (a dictation's own words).
    public func cleanDictation(_ transcript: String) async -> String {
        var cleaned = clean(transcript)
        if let cleaner, !cleaned.isEmpty {
            cleaned = await cleaner.clean(cleaned) ?? cleaned
        }
        return cleaned
    }

    // MARK: - Joins

    /// Transcribe a joint clip (previous speech + real pause + new speech)
    /// and clean it for the join decision.
    public func jointText(_ clip: [Float]) throws -> String {
        clean(try engine.transcribe(samples: clip))
    }

    /// `jointText`, or "" when `failedAsEmpty` and the engine throws (the
    /// app's policy: a failed joint clip decides nothing → `.unmatched`).
    func jointText(_ clip: [Float], failedAsEmpty: Bool) throws -> String {
        guard failedAsEmpty else { return try jointText(clip) }
        return clean((try? engine.transcribe(samples: clip)) ?? "")
    }

    /// The previous hands-free chunk's audio, for the joint clip.
    public struct ChunkAudio: Sendable {
        public let samples: [Float]
        /// Index of the first / last speech sample within `samples`.
        public let firstSpeech: Int
        public let lastSpeech: Int
        public init(samples: [Float], firstSpeech: Int, lastSpeech: Int) {
            self.samples = samples
            self.firstSpeech = firstSpeech
            self.lastSpeech = lastSpeech
        }
    }

    /// Result of the hands-free join step for one chunk.
    public enum HandsFreeStep: Equatable, Sendable {
        /// Nothing was held: type the chunk as a normal dictation.
        case fresh(text: String)
        /// The previous chunk's held mark was decided from a joint clip.
        /// `joined` is what to type in place (mark or not + `next`).
        case joined(held: HeldMarkJoiner.Held, decision: HandsFreeJoin.Decision, next: String, joined: String)
        /// A mark was held but the previous chunk's audio is gone (cannot
        /// happen in a live session); nothing to decide.
        case unresolved
    }

    /// Decide a hands-free join for `plan` (from `HeldMarkJoiner.accept`).
    /// `jointSeconds` receives the joint transcription time, if any.
    public func handsFreeStep(_ plan: HeldMarkJoiner.Plan, previous: ChunkAudio?, current: ChunkAudio,
                              jointSeconds: inout Duration?, failedJointAsEmpty: Bool = false) throws -> HandsFreeStep {
        switch plan {
        case .fresh(let text):
            return .fresh(text: text)
        case .needsJoin(let held, let next):
            guard let previous else { return .unresolved }
            let clip = HandsFreeJoin.jointClip(a: previous.samples, aLastSpeechEnd: previous.lastSpeech,
                                               b: current.samples, bFirstSpeechStart: current.firstSpeech)
            let clock = ContinuousClock(), start = clock.now
            let joint = try jointText(clip, failedAsEmpty: failedJointAsEmpty)
            jointSeconds = clock.now - start
            let decision = HandsFreeJoin.decide(previousBody: held.body, jointText: joint)
            return .joined(held: held, decision: decision, next: next,
                           joined: HandsFreeJoin.joined(mark: held.mark, decision: decision, next: next))
        }
    }

    /// Cross-dictation join (BEA-677): decide the previous dictation's full
    /// stop from a joint clip, when worth deciding. nil = no decision (the
    /// field guards then leave the previous text alone).
    public func crossDecision(previous: CrossDictationJoin.Previous?, previousAudio: ChunkAudio?,
                              samples: [Float], pid: pid_t?, startedAt: Date,
                              jointSeconds: inout Duration?,
                              failedJointAsEmpty: Bool = false) throws -> HandsFreeJoin.Decision? {
        guard let previous, let previousAudio,
              CrossDictationJoin.worthDeciding(previous: previous, pid: pid, startedAt: startedAt),
              let bounds = CrossDictationJoin.speechBounds(samples) else { return nil }
        let clip = HandsFreeJoin.jointClip(a: previousAudio.samples, aLastSpeechEnd: previousAudio.lastSpeech,
                                           b: samples, bFirstSpeechStart: bounds.first)
        let clock = ContinuousClock(), start = clock.now
        let joint = try jointText(clip, failedAsEmpty: failedJointAsEmpty)
        jointSeconds = clock.now - start
        return CrossDictationJoin.decide(previous: previous, jointText: joint)
    }
}

// MARK: - Hands-free replay (eval harness)

extension DictationPipeline {
    public struct HandsFreeReplay: Sendable, Equatable {
        public var chunks: [String] = []
        public var decisions: [String] = []
        public var typed = ""
        public var jointSeconds = 0.0
        /// Per inserted chunk (BEA-941 latency sweep): cut sample (end of the
        /// chunk's audio), last speech sample, transcription seconds, forced by cap.
        public var chunkCutSample: [Int] = []
        public var chunkLastSpeech: [Int] = []
        public var chunkSeconds: [Double] = []
        public var chunkForced: [Bool] = []
        /// Streaming PoC replay (BEA-941, `stream: true`): the field text rebuilt
        /// from the StreamingTypist edits (must equal `typed`), chars typed before
        /// the chunk ended, corrections and Backspaced chars, split into
        /// corrections caused by the chunk's join (lead/mark/case at its start)
        /// and by changed words.
        public var streamField = ""
        public var streamEarlyChars = 0
        public var streamWordCorrections = 0
        public var streamJoinCorrections = 0
        public var streamBackspaced = 0
        public var streamPreviews = 0
        /// Phase 2: joins decided early (at the first preview, from A's tail +
        /// pause + B-so-far) and how many matched the end-of-chunk decision.
        public var streamEarlyJoins = 0
        public var streamEarlyJoinAgree = 0
    }

    /// Replay a recording the way the app's hands-free pump handles it:
    /// PauseSegmenter cuts (fed in 100 ms blocks), each chunk transcribed
    /// alone, held marks decided from a joint clip, and the self-tracked text
    /// stage between pieces. Used by `susurro-cli --handsfree` and the golden
    /// tests (BEA-664).
    public func replayHandsFree(_ samples: [Float], minPause: Double? = nil, maxSegment: Double? = nil,
                                capCutWindow: Double? = nil, stream: Bool = false,
                                previewStep: Double = HandsFreeStreaming.previewStep, earlyJoin: Bool = true) throws -> HandsFreeReplay {
        var config = PauseSegmenter.Config()
        if let minPause { config.minPause = minPause }
        if let maxSegment { config.maxSegment = maxSegment }
        config.capCutWindow = capCutWindow
        var seg = PauseSegmenter(config: config)
        var cuts: [PauseSegmenter.Cut] = []
        var fed = 0
        while fed < samples.count {
            let end = min(samples.count, fed + 1600)
            cuts += seg.append(Array(samples[fed..<end])); fed = end
        }
        if let last = seg.finish(totalSamples: samples.count) { cuts.append(last) }
        var joiner = HeldMarkJoiner()
        var prev: ChunkAudio?
        var start = 0
        var out = HandsFreeReplay()
        for cut in cuts {
            let s0 = HandsFreeJoin.trimmedStart(chunkStart: start, firstSpeech: cut.firstSpeech)
            let chunk = Array(samples[s0..<cut.sample]); start = cut.sample
            guard cut.hasSpeech else { continue }
            // Streaming PoC: provisional transcripts of the chunk-so-far every
            // `previewStep` s, fed to a StreamingTypist (lead/case as the fresh path).
            var typist = StreamingTypist(lead: out.typed.isEmpty ? "" : " ")
            var earlyDecision: HandsFreeJoin.Decision?
            if stream {
                let step = Int(previewStep * 16_000)
                var k = 1
                let before = out.typed
                var render: (String) -> String = { t in
                    before.isEmpty ? t : ContinuationCase().apply(t, InsertContext(before: before, source: .selfTracked))
                }
                while k * step < chunk.count - 4_800 {
                    let partialAudio = Array(chunk[0..<(k * step)])
                    let partial = clean(try engine.transcribe(samples: partialAudio))
                    out.streamPreviews += 1
                    // Phase 2: a mark is held from the previous chunk -> decide the
                    // join now from A's tail + pause + B-so-far, so the streamed
                    // span starts with the right mark/space/case.
                    if k == 1, earlyJoin, let held = joiner.held, held.pid == 1, let previous = prev {
                        let first = max(0, (cut.firstSpeech ?? s0) - s0)
                        let clip = HandsFreeJoin.jointClip(a: previous.samples, aLastSpeechEnd: previous.lastSpeech,
                                                           b: partialAudio, bFirstSpeechStart: min(first, partialAudio.count))
                        let d = HandsFreeJoin.decide(previousBody: held.body, jointText: try jointText(clip, failedAsEmpty: false))
                        earlyDecision = d
                        out.streamEarlyJoins += 1
                        switch d {
                        case .sentenceBreak, .unmatched:
                            typist.lead = String(held.mark) + " "; render = { $0 }
                        case .continuation:
                            typist.lead = " "
                            render = { ContinuationCase().apply($0, InsertContext(before: "x", source: .selfTracked)) }
                        }
                    }
                    if let e = typist.preview(partial, render: render) {
                        out.streamField.removeLast(e.deleteBackward); out.streamField += e.text
                        out.streamEarlyChars += e.text.count; out.streamBackspaced += e.deleteBackward
                        if e.deleteBackward > 0 { out.streamWordCorrections += 1 }
                    }
                    k += 1
                }
            }
            let tStart = Date()
            let text = clean(try engine.transcribe(samples: chunk))
            let tSec = -tStart.timeIntervalSinceNow
            guard !text.isEmpty else { continue }
            out.chunks.append(text)
            out.chunkCutSample.append(cut.sample)
            out.chunkLastSpeech.append(cut.lastSpeech ?? cut.sample)
            out.chunkSeconds.append(tSec)
            out.chunkForced.append(cut.forced)
            let first = max(0, (cut.firstSpeech ?? s0) - s0)
            let lastS = min(chunk.count, max(0, (cut.lastSpeech ?? cut.sample) - s0))
            let current = ChunkAudio(samples: chunk, firstSpeech: first, lastSpeech: lastS)
            let previous = prev
            prev = current
            var jointTime: Duration?
            let typedBefore = out.typed
            switch try handsFreeStep(joiner.accept(text, pid: 1), previous: previous, current: current,
                                     jointSeconds: &jointTime) {
            case .fresh(let t):
                // The app's text stage: after unmarked text, ContinuationCase.
                let ctx = InsertContext(before: out.typed.isEmpty ? nil : out.typed, source: .selfTracked)
                out.typed += (out.typed.isEmpty ? "" : " ") + (out.typed.isEmpty ? t : ContinuationCase().apply(t, ctx))
            case .joined(_, let d, _, let joined):
                out.decisions.append("\(d)")
                if let earlyDecision, earlyDecision == d { out.streamEarlyJoinAgree += 1 }
                out.typed += joined
            case .unresolved:
                break
            }
            if stream {
                let typedNow = String(out.typed.dropFirst(typedBefore.count))
                let span = typist.streamed
                let common = span.commonPrefix(with: typedNow).count
                let e = typist.commit(typedNow)
                if e.deleteBackward > 0 {
                    // Divergence inside the lead + first word = the join (mark,
                    // space, first-letter case); later = a changed word.
                    let leadLen = span.prefix(while: { $0 == " " }).count
                    let firstWordEnd = leadLen + (span.dropFirst(leadLen).firstIndex(of: " ").map {
                        span.dropFirst(leadLen).distance(from: span.dropFirst(leadLen).startIndex, to: $0) } ?? span.count - leadLen)
                    if common < firstWordEnd { out.streamJoinCorrections += 1 } else { out.streamWordCorrections += 1 }
                }
                out.streamField.removeLast(e.deleteBackward); out.streamField += e.text
                out.streamBackspaced += e.deleteBackward
            }
            if let jointTime {
                out.jointSeconds += Double(jointTime.components.seconds) + Double(jointTime.components.attoseconds) / 1e18
            }
        }
        if let m = joiner.stop() {
            out.typed.append(m)
            if stream { out.streamField.append(m) }
        }
        return out
    }
}


/// Streaming (BEA-941) cadence shared by the app pump and the offline replay.
public enum HandsFreeStreaming {
    /// Seconds of new chunk audio between previews. 1.5 -> 1.0 s by board choice
    /// (BEA-941): about 0.5 s less lag, final text unchanged (the commit is the normal pass).
    public static let previewStep: Double = 1.0
    public static var previewStepSamples: Int { Int(previewStep * 16_000) }
}
