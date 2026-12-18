import Foundation

/// Shared number-formatting stage (BEA-939, board decision on BEA-630):
/// engine-agnostic, runs in `DictationPipeline` after `TranscriptFilter` and
/// before `PostProcessor`. Per-engine defaults: on for Cohere, off for
/// Parakeet (which keeps its own `ParakeetNumberRules` inside the engine) and
/// whisper, so their output stays byte-identical until a measurement says
/// otherwise. The user's "Format Numbers" toggle (`Settings.formatNumbers`,
/// default on) switches it off for every engine.
public enum NumberFormatting {
    /// Engines the stage runs for when the toggle is on.
    public static func isDefaultOn(for engine: EngineKind) -> Bool {
        engine == .cohere
    }

    /// Idempotent: text that is already formatted passes through unchanged.
    public static func apply(_ text: String, engine: EngineKind, enabled: Bool) -> String {
        guard enabled, isDefaultOn(for: engine), !text.isEmpty else { return text }
        return CohereNumberRules.apply(text)
    }
}
