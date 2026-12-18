import Foundation
import Testing
@testable import SusurroCore

/// BEA-935: Cohere output through Susurro's text pipeline. The golden rows
/// (Fixtures/golden/post_cohere_*.tsv) run in DictationPipelineTests; these
/// cover the silence gate and the doubled-mark rule the goldens exposed.
@Suite struct CohereTextHandlingTests {
    // MARK: silence / short-clip gate (Cohere invents text on near-empty input)

    @Test func emptyAndTooShortClipsAreSilent() {
        #expect(!CohereEngine.hasSpeechEnergy([]))
        // 50 ms of loud audio is still under the 0.1 s floor.
        #expect(!CohereEngine.hasSpeechEnergy([Float](repeating: 0.3, count: 800)))
    }

    @Test func digitalSilenceIsSilent() {
        #expect(!CohereEngine.hasSpeechEnergy([Float](repeating: 0, count: 3_200)))   // 0.2 s -> "Yeah." ungated
        #expect(!CohereEngine.hasSpeechEnergy([Float](repeating: 0, count: 32_000)))
    }

    @Test func faintNoiseBelowFloorIsSilent() {
        let faint = (0..<16_000).map { Float(sin(Double($0) * 0.3)) * 0.002 }
        #expect(!CohereEngine.hasSpeechEnergy(faint))
    }

    @Test func shortSpeechBurstPasses() {
        // 0.1 s clip whose last 20 ms frame carries speech-level energy.
        var clip = [Float](repeating: 0, count: 1_600)
        for i in 1_280..<1_600 { clip[i] = Float(sin(Double(i) * 0.2)) * 0.1 }
        #expect(CohereEngine.hasSpeechEnergy(clip))
    }

    // MARK: post-processing of Cohere's own punctuation around triggers

    private func rules() -> PostProcessor {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("susurro-cohere-text-\(UUID().uuidString)/rules.json")
        return PostProcessor(userRulesURL: url)
    }

    @Test(arguments: [
        ("Is it ready? Question mark.", "Is it ready?"),
        ("Wait! Exclamation point. That is wrong.", "Wait! That is wrong."),
        ("Buy milk, comma, eggs, comma, and bread, period.", "Buy milk, eggs, and bread."),
        ("Note colon call the plumber tomorrow.", "Note: call the plumber tomorrow."),
        ("First line, new line, second line.", "First line\nsecond line."),
    ])
    func cohereTriggers(_ raw: String, _ expected: String) {
        #expect(rules().process(raw) == expected)
    }

    @Test func realQuestionBeforeOtherTriggerSurvives() {
        // Only the same mark is folded; a "?" ahead of "new line" stays.
        #expect(rules().process("Is it ready? New line. Yes.") == "Is it ready?\nYes.")
    }
}
