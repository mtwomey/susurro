import Testing
@testable import SusurroCore

/// Hallucination-token stripping. `engine` nil is the default call (whisper).
@Suite struct TranscriptFilterTests {
    @Test(arguments: [
        // whisper silence hallucinations become empty
        ("[BLANK_AUDIO]", nil, ""),
        (" [MUSIC PLAYING] ", nil, ""),
        // embedded tokens are removed
        ("hello [inaudible] world", nil, "hello world"),
        ("hi [MUSIC] there", .whisper, "hi there"),
        // normal text and parentheses are untouched
        ("Just a normal sentence.", nil, "Just a normal sentence."),
        ("call the function (with retries) now", nil, "call the function (with retries) now"),
        // Parakeet keeps brackets but still normalises whitespace
        ("Use arr [0] here", .parakeet, "Use arr [0] here"),
        ("  Hello   world. ", .parakeet, "Hello world."),
    ] as [(input: String, engine: EngineKind?, expected: String)])
    func stripHallucinations(_ c: (input: String, engine: EngineKind?, expected: String)) {
        let out = c.engine.map { TranscriptFilter.stripHallucinations(c.input, engine: $0) }
            ?? TranscriptFilter.stripHallucinations(c.input)
        #expect(out == c.expected)
    }
}
