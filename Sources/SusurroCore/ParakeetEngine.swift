import FluidAudio
import Foundation

public enum ParakeetEngineError: Error, CustomStringConvertible {
    case modelFilesMissing(String)

    public var description: String {
        switch self {
        case .modelFilesMissing(let path): "Parakeet model files missing or incomplete at \(path)"
        }
    }
}

/// NVIDIA Parakeet TDT 0.6B v2 (English) through FluidAudio's Core ML
/// `AsrManager`. Apple Silicon only (the catalog hides it elsewhere).
///
/// Honours the `TranscriptionEngine` contract:
/// - **Warm load:** `init(modelDirectory:)` loads the Core ML models from a
///   Susurro-owned directory (`ModelManager` downloads it; see
///   docs/history/PARAKEET_PLAN.md) and initializes the manager once. Nothing is
///   downloaded and nothing is written to FluidAudio's own cache.
/// - **Serialized:** `AsrManager` is a non-`Sendable` class with mutable
///   decoder state, so every call into it goes through `lock`, one at a time.
///   That is what justifies `@unchecked Sendable`.
/// - **Sync bridge:** FluidAudio's API is async while the protocol is sync (the
///   app calls it from a detached task, the CLI from top-level code). Each call
///   runs the async work in a detached task and blocks the caller until done.
public final class ParakeetEngine: TranscriptionEngine, @unchecked Sendable {
    public static let sampleRate = 16_000
    public var kind: EngineKind { .parakeet }

    /// FluidAudio rejects buffers under one second (`ASRError.invalidAudioData`);
    /// short push-to-talk taps are padded with silence up to this length.
    static let minimumSamples = 16_000

    private let manager: ManagerBox
    private let lock = NSLock()

    /// Loads the v2 models from `modelDirectory` (the
    /// `parakeet-tdt-0.6b-v2-coreml` folder). Blocking, and slow on first use
    /// (Core ML compile); call it off the main thread.
    public init(modelDirectory: URL) throws {
        // AsrModels.load(from:) silently re-downloads (~450 MB) when files are
        // missing. A broken model directory must fail the load instead
        // ("Model load failed"); downloading is ModelManager's job.
        //
        // FluidAudio 0.18 resolves modelsExist/load against
        // parent + Repo.folderName, which now strips "-coreml"
        // ("parakeet-tdt-0.6b-v2"), so both miss Susurro's existing
        // "parakeet-tdt-0.6b-v2-coreml" folder and load() would re-download.
        // Check the files here and load this exact directory via loadLocal.
        let required = ["Preprocessor.mlmodelc", "Encoder.mlmodelc", "Decoder.mlmodelc",
                        "JointDecision.mlmodelc", "parakeet_vocab.json"]
        guard required.allSatisfy({
            FileManager.default.fileExists(atPath: modelDirectory.appendingPathComponent($0).path)
        }) else {
            throw ParakeetEngineError.modelFilesMissing(modelDirectory.path)
        }
        manager = try Self.runBlocking {
            let models = try AsrModels.loadLocal(from: modelDirectory, version: .v2)
            // FluidAudio 0.18: initialize(models:) became loadModels(_:).
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            return ManagerBox(manager)
        }
    }

    /// Trailing silence appended to every utterance (BEA-643). Push-to-talk
    /// cuts the audio at the last word, which Parakeet never saw in training:
    /// it drops the final ?/. and formats worse ("three thirty PM" for
    /// "3:30 p.m."). 2 s of silence fixed both on Matthew's own recordings
    /// (reference errors 31 -> 10, no clip worse, 14/14 final marks); see
    /// docs/history/PARAKEET_PLAN.md.
    static let trailingSilenceSamples = 32_000

    /// FluidAudio decodes <= 240,000 samples (15 s) in one window and longer
    /// audio through overlapping chunks. Padding never pushes an utterance
    /// across that boundary.
    static let singleWindowSamples = 240_000

    /// Silence to append to an utterance of `count` samples.
    static func trailingPad(for count: Int) -> Int {
        guard count < singleWindowSamples else { return 0 }
        return min(trailingSilenceSamples, singleWindowSamples - count)
    }

    public func transcribe(samples: [Float]) throws -> String {
        guard !samples.isEmpty else { return "" }
        let manager = self.manager
        lock.lock()
        defer { lock.unlock() }
        let pass: ([Float]) throws -> String = { input in
            try Self.runBlocking {
                // FluidAudio 0.18 dropped `source:`; the caller owns the TDT
                // decoder state. A fresh state per utterance = 0.9.1 behaviour.
                var state = TdtDecoderState.make()
                return try await manager.value.transcribe(input, decoderState: &state).text
            }.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let pad = Self.trailingPad(for: samples.count)
        let text = try pass(Self.padded(samples + [Float](repeating: 0, count: pad)))
        // Near or over 15 s the full pad doesn't fit in one window. If the final
        // mark is then missing, take only the mark from a fully padded pass and
        // keep this pass's words.
        guard pad < Self.trailingSilenceSamples, Self.needsTerminalMark(text) else {
            return ParakeetNumberRules.apply(text)
        }
        let marked = try pass(samples + [Float](repeating: 0, count: Self.trailingSilenceSamples))
        // Number rules (BEA-646): Parakeet spells out times, dates and percents
        // on some decodes; rewrite only the unambiguous ones.
        return ParakeetNumberRules.apply(Self.withTerminalMark(text, from: marked))
    }

    static let terminalMarks: Set<Character> = [".", "?", "!"]

    static func needsTerminalMark(_ text: String) -> Bool {
        guard let last = text.last else { return false }
        return !terminalMarks.contains(last)
    }

    /// `body` plus the final ?/./! of `paddedText`, if it has one; the padded
    /// pass's words are never used.
    static func withTerminalMark(_ body: String, from paddedText: String) -> String {
        guard needsTerminalMark(body),
              let mark = paddedText.trimmingCharacters(in: .whitespacesAndNewlines).last,
              terminalMarks.contains(mark) else { return body }
        return body + String(mark)
    }

    static func padded(_ samples: [Float]) -> [Float] {
        guard samples.count < minimumSamples else { return samples }
        return samples + [Float](repeating: 0, count: minimumSamples - samples.count)
    }

    // MARK: - async -> sync bridge

    /// Carries the non-`Sendable` manager across task boundaries. Access is
    /// serialized by the owning engine's lock.
    private final class ManagerBox: @unchecked Sendable {
        let value: AsrManager
        init(_ value: AsrManager) { self.value = value }
    }

    private final class ResultBox<T>: @unchecked Sendable {
        var result: Result<T, Error>?
    }

    private static func runBlocking<T>(_ operation: @escaping @Sendable () async throws -> T) throws -> T {
        let done = DispatchSemaphore(value: 0)
        let box = ResultBox<T>()
        Task.detached(priority: .userInitiated) {
            do { box.result = .success(try await operation()) } catch { box.result = .failure(error) }
            done.signal()
        }
        done.wait()
        return try box.result!.get()
    }
}
