import Foundation
import Testing
@testable import SusurroCore

@Suite struct ParakeetEngineTests {
    /// Short buffers are zero-padded to one second (16 000 samples); longer
    /// ones are untouched.
    @Test(arguments: [(4_800, 16_000), (20_000, 20_000)])
    func paddedToOneSecond(_ count: Int, _ paddedCount: Int) {
        let samples = [Float](repeating: 0.5, count: count)
        let padded = ParakeetEngine.padded(samples)
        #expect(padded.count == paddedCount)
        #expect(Array(padded.prefix(count)) == samples)
        #expect(padded.dropFirst(count).allSatisfy { $0 == 0 })
    }

    /// An incomplete model directory must throw (-> "Model load failed"),
    /// never fall through to FluidAudio's silent re-download.
    @Test(arguments: [EngineKind.parakeet, .cohere])
    func incompleteDirectoryFailsWithoutDownloading(_ engine: EngineKind) throws {
        let parent = FileManager.default.temporaryDirectory
            .appendingPathComponent("susurro-\(engine.rawValue)-\(UUID().uuidString)")
        let name = engine == .parakeet ? "parakeet-tdt-0.6b-v2-coreml" : "cohere-transcribe-2.0-nano-coreml-q8"
        let dir = parent.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        #expect {
            _ = try TranscriptionEngines.load(modelPath: dir.path, engine: engine)
        } throws: { error in
            engine == .parakeet ? error is ParakeetEngineError : error is CohereEngineError
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }

    // MARK: - two-pass terminal punctuation (BEA-643)

    @Test(arguments: [
        // Only the final mark comes from the padded pass, which may reformat the
        // body ("3.30", hallucinated "Yeah.").
        ("The meeting is at 3:30 p.m", "The meeting is at 3.30 p.m. Yeah.", "The meeting is at 3:30 p.m."),
        ("Hey are you coming to lunch today", "Hey are you coming to lunch today?", "Hey are you coming to lunch today?"),
        ("Watch out", "Watch out! ", "Watch out!"),
        // The body is unchanged when the padded pass has no mark.
        ("Let me know", "Let me know", "Let me know"),
        ("Let me know", "", "Let me know"),
        ("Let me know", "Let me know,", "Let me know"),
        // Already-punctuated text keeps its own mark.
        ("Done.", "Done?", "Done."),
    ] as [(text: String, padded: String, expected: String)])
    func withTerminalMark(_ c: (text: String, padded: String, expected: String)) {
        #expect(ParakeetEngine.withTerminalMark(c.text, from: c.padded) == c.expected)
    }

    /// Already-punctuated (or empty) text skips the second pass.
    @Test(arguments: [("Done.", false), ("Really?", false), ("", false), ("Not yet", true)])
    func needsTerminalMark(_ text: String, _ needs: Bool) {
        #expect(ParakeetEngine.needsTerminalMark(text) == needs)
    }

    /// Utterances get two seconds of trailing silence, but the pad never
    /// crosses the fifteen-second window.
    @Test(arguments: [(48_000, 32_000), (1, 32_000), (220_000, 20_000), (240_000, 0), (300_000, 0)])
    func trailingPad(_ samples: Int, _ pad: Int) {
        #expect(ParakeetEngine.trailingPad(for: samples) == pad)
    }
}
