import Foundation
import Testing
@testable import SusurroCore

/// BEA-934: Cohere Transcribe 2.0 Nano catalog entry, settings defaults and
/// engine selection. Loading the real model is exercised by the CLI A/B run.
@MainActor
@Suite struct CohereEngineTests {
    private var nano: CatalogModel { ModelManager.model(id: ModelManager.cohereNanoID)! }

    @Test func catalogEntry() {
        #expect(nano.engine == .cohere)
        #expect(nano.isDirectory)
        #expect(nano.repo == "FluidInference/cohere-transcribe-2.0-nano-coreml")
        #expect(nano.repoSubfolder == "q8")
        #expect(nano.storageName == "cohere-transcribe-2.0-nano-coreml-q8")
        #expect(nano.requiredEntries == ["cohere_encoder_v3.mlmodelc",
                                         "cohere_decoder_cache_external_v4.mlmodelc", "vocab.json"])
        #expect(EngineKind.cohere.descriptor.defaultModelID == ModelManager.cohereNanoID)
        // Spike verdict: no 2B in the catalog.
        #expect(!ModelManager.catalog.contains { $0.engine == .cohere && $0.id != ModelManager.cohereNanoID })
    }

    @Test func appleSiliconOnly() {
        #expect(EngineKind.cohere.capabilities.requiresAppleSilicon)
        #expect(!ModelManager.available(appleSilicon: false).contains { $0.engine == .cohere })
        #expect(ModelManager.available(appleSilicon: true).contains { $0.engine == .cohere })
    }

    /// Cohere is opt-in: the default model and an existing activeModelID stay put.
    @Test func defaultAndActiveModelUntouched() {
        #expect(ModelManager.defaultModelID == "small.en")
        let suite = "susurro-cohere-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        #expect(ModelManager(modelsDir: dir, defaults: defaults).activeModelID == "small.en")
        defaults.set(ModelManager.parakeetV2ID, forKey: "activeModelID")
        #expect(ModelManager(modelsDir: dir, defaults: defaults).activeModelID == ModelManager.parakeetV2ID)
    }

    @Test func repoSubfolderPathsAreStripped() {
        let files = [ModelManager.RepoFile(type: "file", path: "q8/vocab.json", size: 1),
                     ModelManager.RepoFile(type: "file", path: "q8/cohere_encoder_v3.mlmodelc/weights/weight.bin", size: 2),
                     ModelManager.RepoFile(type: "file", path: "f16/vocab.json", size: 3)]
        let rel = ModelManager.relativeTo("q8", files)
        #expect(rel.map(\.path) == ["vocab.json", "cohere_encoder_v3.mlmodelc/weights/weight.bin"])
        #expect(ModelManager.relativeTo("", files) == files)
    }

    @Test func settingsDefaultsAndPersistence() {
        let suite = "susurro-cohere-settings-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Settings(defaults: defaults)
        #expect(Settings.Key.cohereLanguage == "cohereLanguage")
        #expect(Settings.Key.cohereTranscriptMode == "cohereTranscriptMode")
        #expect(settings.cohereLanguage == .pinned("en"))
        #expect(settings.cohereTranscriptMode == .clean)
        #expect(settings.cohereOptions == .default)
        settings.cohereLanguage = .auto
        settings.cohereTranscriptMode = .verbatim
        let reread = Settings(defaults: defaults)
        #expect(reread.cohereLanguage == .auto)
        #expect(reread.cohereTranscriptMode == .verbatim)
        #expect(defaults.string(forKey: "cohereLanguage") == "auto")
        // Unknown stored mode falls back to clean.
        defaults.set("bogus", forKey: "cohereTranscriptMode")
        #expect(reread.cohereTranscriptMode == .clean)
    }

    @Test func optionsMapToFluidAudio() {
        #expect(CohereOptions.default.fluidLanguage == .english)
        #expect(CohereOptions.default.fluidMode == .clean)
        #expect(CohereOptions(language: .auto).fluidLanguage == nil)
        #expect(CohereOptions(language: .pinned("fr")).fluidLanguage?.rawValue == "fr")
        #expect(CohereOptions(mode: .verbatim).fluidMode == .verbatim)
    }

    /// Directory shape alone can't separate Parakeet and Cohere; the encoder does.
    @Test func engineSelectionByPath() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("cohere-kind-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        #expect(TranscriptionEngines.kind(ofPath: dir.path) == .parakeet)
        try fm.createDirectory(at: dir.appendingPathComponent("cohere_encoder_v3.mlmodelc"),
                               withIntermediateDirectories: true)
        #expect(TranscriptionEngines.kind(ofPath: dir.path) == .cohere)
        #expect(TranscriptionEngines.kind(ofPath: "/nonexistent/ggml-small.en.bin") == .whisper)
    }

    @Test func loadFailsOnIncompleteDirectory() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cohere-empty-\(UUID().uuidString)")
        #expect(throws: CohereEngineError.self) { try CohereEngine(modelDirectory: dir) }
    }
}
