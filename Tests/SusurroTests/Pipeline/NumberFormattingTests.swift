import Foundation
import Testing
@testable import SusurroCore

/// The shared number-formatting stage (BEA-939): per-engine defaults and the
/// Format Numbers toggle, through the real DictationPipeline.
@Suite struct NumberFormattingTests {
    static let raw = "Meet me at three thirty on May fifth and call five five five one two one two."

    @Test func cohereFormatsWhenToggleOn() {
        #expect(NumberFormatting.apply(Self.raw, engine: .cohere, enabled: true)
            == "Meet me at 3:30 on May 5th and call 5551212.")
    }

    @Test func toggleOffLeavesCohereOutputAsIs() {
        #expect(NumberFormatting.apply(Self.raw, engine: .cohere, enabled: false) == Self.raw)
    }

    @Test(arguments: [EngineKind.parakeet, .whisper])
    func otherEnginesUntouched(engine: EngineKind) {
        #expect(!NumberFormatting.isDefaultOn(for: engine))
        #expect(NumberFormatting.apply(Self.raw, engine: engine, enabled: true) == Self.raw)
    }

    @Test func idempotent() {
        let once = NumberFormatting.apply(Self.raw, engine: .cohere, enabled: true)
        #expect(NumberFormatting.apply(once, engine: .cohere, enabled: true) == once)
    }

    @Test func pipelineRunsStageBeforePostProcessor() {
        let on = DictationPipeline(engine: FakeEngine(.cohere, transcripts: []), postProcessor: freshRules())
        let off = DictationPipeline(engine: FakeEngine(.cohere, transcripts: []), postProcessor: freshRules(),
                                    formatNumbers: false)
        #expect(on.postProcessed(Self.raw) == "Meet me at 3:30 on May 5th and call 5551212.")
        #expect(off.postProcessed(Self.raw) == Self.raw)
    }

    @Test func settingDefaultsOn() {
        let d = UserDefaults(suiteName: "NumberFormattingTests-\(UUID().uuidString)")!
        let s = Settings(defaults: d)
        #expect(s.formatNumbers)
        s.formatNumbers = false
        #expect(!Settings(defaults: d).formatNumbers)
    }
}
