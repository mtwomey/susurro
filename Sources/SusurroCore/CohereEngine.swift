import CoreML
import FluidAudio
import Foundation

public enum CohereEngineError: Error, CustomStringConvertible {
    case modelFilesMissing(String)

    public var description: String {
        switch self {
        case .modelFilesMissing(let path): "Cohere model files missing or incomplete at \(path)"
        }
    }
}

/// User-facing Cohere options (persisted through `Settings`).
public struct CohereOptions: Sendable, Equatable {
    /// Spoken language: a pinned language, or auto-detect.
    public enum Language: Sendable, Equatable {
        case pinned(String)   // ISO code, e.g. "en"
        case auto

        /// Persisted string: "auto" or the language code.
        public var storageValue: String {
            switch self {
            case .auto: "auto"
            case .pinned(let code): code
            }
        }

        public init(storageValue: String?) {
            switch storageValue {
            case nil, "": self = .pinned("en")
            case "auto": self = .auto
            case let code?: self = .pinned(code)
            }
        }
    }

    /// Clean drops fillers and repetitions; verbatim keeps them.
    public enum Mode: String, Sendable, Equatable, CaseIterable {
        case clean, verbatim
    }

    public var language: Language
    public var mode: Mode

    public init(language: Language = .pinned("en"), mode: Mode = .clean) {
        self.language = language
        self.mode = mode
    }

    /// Susurro's defaults: English pinned, clean transcript (spike BEA-932).
    public static let `default` = CohereOptions()

    var fluidLanguage: CohereAsrConfig.Language? {
        switch language {
        case .auto: nil
        case .pinned(let code): CohereAsrConfig.Language(rawValue: code) ?? .english
        }
    }

    var fluidMode: CohereAsrConfig.TranscriptMode {
        switch mode {
        case .clean: .clean
        case .verbatim: .verbatim
        }
    }
}

/// Cohere Transcribe 2.0 Nano (q8 Core ML) through FluidAudio's
/// `CoherePipeline`. Apple Silicon only. See docs/COHERE_PLAN.md.
///
/// Honours the `TranscriptionEngine` contract the same way `ParakeetEngine`
/// does: warm load from a Susurro-owned directory (never downloads), every
/// call serialized through `lock`, async FluidAudio API bridged to sync.
/// The first load compiles for the ANE (~30 s on M2 Pro); callers already
/// show the EngineState loading status for slow loads.
public final class CohereEngine: TranscriptionEngine, @unchecked Sendable {
    public static let sampleRate = 16_000
    public var kind: EngineKind { .cohere }

    /// The runtime file set Susurro downloads (q8 subfolder of the HF repo).
    public static let requiredEntries = ["cohere_encoder_v3.mlmodelc",
                                         "cohere_decoder_cache_external_v4.mlmodelc",
                                         "vocab.json"]

    public let options: CohereOptions
    private let pipeline: PipelineBox
    private let lock = NSLock()

    public init(modelDirectory: URL, options: CohereOptions = .default) throws {
        guard Self.requiredEntries.allSatisfy({
            FileManager.default.fileExists(atPath: modelDirectory.appendingPathComponent($0).path)
        }) else {
            throw CohereEngineError.modelFilesMissing(modelDirectory.path)
        }
        self.options = options
        pipeline = try Self.runBlocking {
            let models = try await CoherePipeline.loadModels(
                encoderDir: modelDirectory, decoderDir: modelDirectory, vocabDir: modelDirectory,
                model: .transcribe2Nano, wordTimestamps: false)
            return PipelineBox(CoherePipeline(), models)
        }
    }

    public func transcribe(samples: [Float]) throws -> String {
        guard Self.hasSpeechEnergy(samples) else { return "" }
        let box = pipeline
        let language = options.fluidLanguage
        let mode = options.fluidMode
        lock.lock()
        defer { lock.unlock() }
        let text = try Self.runBlocking {
            // transcribeLong handles > 35 s audio (hands-free segments) and
            // defers to a single window for push-to-talk lengths.
            try await box.pipeline.transcribeLong(
                audio: samples, models: box.models, language: language, transcriptMode: mode
            ).text
        }.trimmingCharacters(in: .whitespacesAndNewlines)
        // BEA-939: times, dates and digit strings as Parakeet writes them.
        return CohereNumberRules.apply(text)
    }

    // MARK: - Silence gate (BEA-935)

    /// Shorter than this can't hold a word; Cohere still answers it.
    static let minimumSpeechSamples = 1_600            // 0.1 s
    /// 20 ms frames, same floor as `PauseSegmenter.Config.minThreshold`.
    static let frameSamples = 320
    static let silenceRMS: Float = 0.004

    /// Cohere's decoder is a language model: on near-empty input it invents
    /// text (measured: 0.2 s of digital silence -> "Yeah.", 50 ms of faint
    /// noise -> "[a]" or "I mean, it's a bit of a..."). Parakeet and whisper
    /// don't need this, so it lives here. A clip passes when it is at least
    /// 0.1 s long and one 20 ms frame rises above the silence floor.
    static func hasSpeechEnergy(_ samples: [Float]) -> Bool {
        guard samples.count >= minimumSpeechSamples else { return false }
        var start = 0
        while start < samples.count {
            let end = min(start + frameSamples, samples.count)
            var sum: Float = 0
            for i in start..<end { sum += samples[i] * samples[i] }
            if (sum / Float(end - start)).squareRoot() > silenceRMS { return true }
            start = end
        }
        return false
    }

    // MARK: - async -> sync bridge

    private final class PipelineBox: @unchecked Sendable {
        let pipeline: CoherePipeline
        let models: CoherePipeline.LoadedModels
        init(_ pipeline: CoherePipeline, _ models: CoherePipeline.LoadedModels) {
            self.pipeline = pipeline
            self.models = models
        }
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
