import Foundation
import Testing
@testable import SusurroCore

/// BEA-941 streaming PoC foundations: the setting and the session's partial chunk.
@Suite struct StreamingFoundationTests {
    final class FakeSource: AudioSource {
        var pending: [Float] = []
        func takeAvailable() -> [Float] { defer { pending = [] }; return pending }
        func stop() -> [Float] { takeAvailable() }
    }

    private func tone(_ seconds: Double, amp: Float = 0.2) -> [Float] {
        (0..<Int(seconds * 16_000)).map { amp * sin(Float($0) * 0.2) }
    }

    @Test func streamSettingDefaultsOff() {
        let defaults = UserDefaults(suiteName: "StreamingFoundationTests-\(UUID())")!
        let s = Settings(defaults: defaults)
        #expect(s.streamWhileSpeaking == false)
        s.streamWhileSpeaking = true
        #expect(defaults.bool(forKey: Settings.Key.streamWhileSpeaking))
    }

    @Test func partialIsNilBeforeSpeechThenGrows() {
        var session = HandsFreeSession()
        let src = FakeSource()
        src.pending = [Float](repeating: 0, count: 8_000)
        _ = session.pump(src)
        #expect(session.partial == nil)
        src.pending = tone(1.0)
        _ = session.pump(src)
        let p1 = try! #require(session.partial)
        src.pending = tone(1.0)
        _ = session.pump(src)
        let p2 = try! #require(session.partial)
        #expect(p2.samples.count > p1.samples.count)
        #expect(p1.firstSpeech <= p1.samples.count)
    }

    @Test func partialResetsAfterACut() {
        var session = HandsFreeSession()
        let src = FakeSource()
        src.pending = [Float](repeating: 0, count: 8_000) + tone(1.0) + [Float](repeating: 0, count: 32_000)   // quiet, speech, 2 s pause -> cut
        let pump = session.pump(src)
        #expect(pump.chunks.count == 1)
        #expect(session.partial == nil)
    }
}
