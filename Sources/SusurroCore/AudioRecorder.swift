import AVFoundation
import Foundation

/// Captures microphone audio into an in-memory 16 kHz mono Float32 buffer —
/// whisper's input format. No temp files, no external processes.
public final class AudioRecorder: @unchecked Sendable {
    /// Rebuilt for every recording (BEA-941 AirPods report): a long-lived
    /// engine keeps the input node's format from the device it first saw
    /// (e.g. 48 kHz), and after the default input changes (AirPods: 24 kHz)
    /// `installTap` raises an Objective-C exception ("Failed to create tap due
    /// to format mismatch") that Swift can't catch, so every key press failed
    /// silently until relaunch. A fresh engine binds to the current default input.
    private var engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private var samples: [Float] = []
    private let lock = NSLock()

    public private(set) var isRecording = false

    /// Called with the peak level (0...1) of each captured buffer — feeds the overlay waveform later.
    public var levelHandler: (@Sendable (Float) -> Void)?

    /// Fired if the audio graph changes while recording (mic unplugged, default
    /// input device switched). The recording is no longer trustworthy.
    public var onInterruption: (@Sendable () -> Void)?

    private var configObserver: NSObjectProtocol?

    public enum StartError: Error, Equatable, CustomStringConvertible {
        case noInputDevice
        case formatMismatch(tap: Double, hardware: Double)
        public var description: String {
            switch self {
            case .noInputDevice: return "no input device"
            case let .formatMismatch(tap, hw): return "input format mismatch (tap \(tap) Hz, hardware \(hw) Hz)"
            }
        }
    }

    public init() {
        observe(engine)
    }

    /// The start-time format check, kept pure for tests. No input device: the
    /// tap format has no rate or no channels. installTap would raise an
    /// uncatchable exception when the hardware rate differs from the tap's
    /// (e.g. AirPods at 24 kHz on an engine bound to 48 kHz), so fail as a
    /// Swift error instead. A hardware rate of 0 (unknown) is accepted.
    static func validate(tapRate: Double, channels: UInt32, hardwareRate: Double) throws {
        guard tapRate > 0, channels > 0 else { throw StartError.noInputDevice }
        guard hardwareRate == 0 || hardwareRate == tapRate else {
            throw StartError.formatMismatch(tap: tapRate, hardware: hardwareRate)
        }
    }

    private func observe(_ engine: AVAudioEngine) {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            guard let self, self.isRecording else { return }
            self.onInterruption?()
        }
    }

    deinit {
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
        }
    }

    public func start() throws {
        guard !isRecording else { return }
        lock.lock()
        samples.removeAll(keepingCapacity: true)
        lock.unlock()

        engine = AVAudioEngine()
        observe(engine)
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        let hardware = input.inputFormat(forBus: 0)
        try Self.validate(tapRate: inputFormat.sampleRate, channels: inputFormat.channelCount,
                          hardwareRate: hardware.sampleRate)
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(WhisperEngine.sampleRate),
            channels: 1,
            interleaved: false
        ) else { throw AudioFileLoaderError.conversionFailed }

        converter = AVAudioConverter(from: inputFormat, to: targetFormat)

        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
            self?.process(buffer: buffer, targetFormat: targetFormat)
        }

        engine.prepare()
        try engine.start()
        isRecording = true
    }

    /// Hands-free (BEA-651): returns the samples captured since `start()` or the
    /// last call, and keeps recording. `stop()` then returns only the rest, so
    /// every sample is handed out exactly once.
    public func takeAvailable() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        let captured = samples
        samples.removeAll(keepingCapacity: true)
        return captured
    }

    /// Stops capture and returns everything recorded since `start()` (or since
    /// the last `takeAvailable()`).
    public func stop() -> [Float] {
        guard isRecording else { return [] }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        isRecording = false
        converter = nil

        lock.lock()
        defer { lock.unlock() }
        let captured = samples
        samples = []
        return captured
    }

    private func process(buffer: AVAudioPCMBuffer, targetFormat: AVAudioFormat) {
        guard let converter else { return }
        let ratio = targetFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 64)
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }

        var fed = false
        var convError: NSError?
        converter.convert(to: out, error: &convError) { _, outStatus in
            if fed {
                outStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard convError == nil, let channel = out.floatChannelData else { return }

        let converted = UnsafeBufferPointer(start: channel[0], count: Int(out.frameLength))
        lock.lock()
        samples.append(contentsOf: converted)
        lock.unlock()

        if let levelHandler {
            var peak: Float = 0
            for s in converted { peak = max(peak, abs(s)) }
            levelHandler(min(peak, 1))
        }
    }
}
