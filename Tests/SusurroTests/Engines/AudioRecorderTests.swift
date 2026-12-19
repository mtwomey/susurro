import Testing
@testable import SusurroCore

/// The start-time format check (BEA-941 AirPods report), without audio hardware.
@Suite struct AudioRecorderTests {
    @Test(arguments: [
        (tap: 48_000.0, channels: UInt32(1), hardware: 48_000.0),
        (tap: 24_000.0, channels: UInt32(2), hardware: 24_000.0),
        // Hardware rate unknown: accepted.
        (tap: 48_000.0, channels: UInt32(1), hardware: 0.0),
    ] as [(tap: Double, channels: UInt32, hardware: Double)])
    func matchingFormatStarts(_ c: (tap: Double, channels: UInt32, hardware: Double)) throws {
        try AudioRecorder.validate(tapRate: c.tap, channels: c.channels, hardwareRate: c.hardware)
    }

    @Test(arguments: [
        (tap: 48_000.0, channels: UInt32(1), hardware: 24_000.0,
         error: AudioRecorder.StartError.formatMismatch(tap: 48_000, hardware: 24_000)),
        (tap: 24_000.0, channels: UInt32(1), hardware: 48_000.0,
         error: .formatMismatch(tap: 24_000, hardware: 48_000)),
        (tap: 48_000.0, channels: UInt32(0), hardware: 48_000.0, error: .noInputDevice),
        (tap: 0.0, channels: UInt32(1), hardware: 0.0, error: .noInputDevice),
        // No device wins over a mismatch.
        (tap: 0.0, channels: UInt32(0), hardware: 48_000.0, error: .noInputDevice),
    ] as [(tap: Double, channels: UInt32, hardware: Double, error: AudioRecorder.StartError)])
    func badFormatThrows(_ c: (tap: Double, channels: UInt32, hardware: Double, error: AudioRecorder.StartError)) {
        #expect(throws: c.error) {
            try AudioRecorder.validate(tapRate: c.tap, channels: c.channels, hardwareRate: c.hardware)
        }
    }

    @Test func startErrorDescriptions() {
        #expect(AudioRecorder.StartError.noInputDevice.description == "no input device")
        #expect(AudioRecorder.StartError.formatMismatch(tap: 48_000, hardware: 24_000).description
                == "input format mismatch (tap 48000.0 Hz, hardware 24000.0 Hz)")
    }
}
