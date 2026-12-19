import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

/// Captures microphone audio into an in-memory 16 kHz mono Float32 buffer —
/// whisper's input format. No temp files, no external processes.
///
/// Input-only Core Audio capture (an AUHAL unit with output disabled), not
/// AVAudioEngine. On macOS, AVAudioEngine's input node runs on an aggregate
/// of the default input *and* default output device, so every start also
/// started the output: with AirPods as the output, a push-to-talk press waited
/// ~250–420 ms for the Bluetooth link before the built-in mic recorded
/// (7–70 ms with the speakers). Susurro never plays audio, so it opens only
/// the input device.
///
/// A fresh unit is built for every recording and bound to the current default
/// input (BEA-941 AirPods report: a long-lived engine kept the format of the
/// first device it saw and then failed every start after a switch).
public final class AudioRecorder: @unchecked Sendable {
    private var unit: AudioUnit?
    private var device: AudioDeviceID = 0
    private var deviceFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var samples: [Float] = []
    private let lock = NSLock()

    /// Conversion, metering and storage run here, off the real-time IO thread,
    /// in IO-callback order. `stop()` drains it before returning the samples.
    private let work = DispatchQueue(label: "com.mtwomey.susurro.recorder")
    /// Input frames gathered on `work` until a chunk is full, so the overlay
    /// gets level updates at the same pace as the old 4096-frame tap.
    private var pending: [[Float]] = []
    private var pendingFrames = 0
    private let chunkFrames = 4096

    /// IO thread only: scratch buffer `AudioUnitRender` writes into.
    private var renderList: UnsafeMutableAudioBufferListPointer?
    private var renderCapacity: UInt32 = 0

    public private(set) var isRecording = false

    /// Called with the peak level (0...1) of each captured buffer — feeds the overlay waveform later.
    public var levelHandler: (@Sendable (Float) -> Void)?

    /// Fired if the input changes while recording (mic unplugged, default
    /// input device switched, its sample rate changed). The recording is no
    /// longer trustworthy. Output-device changes no longer interrupt.
    public var onInterruption: (@Sendable () -> Void)?

    private var listenersInstalled = false

    public enum StartError: Error, CustomStringConvertible {
        case noInputDevice
        case formatMismatch(tap: Double, hardware: Double)
        case coreAudio(String, OSStatus)
        public var description: String {
            switch self {
            case .noInputDevice: return "no input device"
            case let .formatMismatch(tap, hw): return "input format mismatch (tap \(tap) Hz, hardware \(hw) Hz)"
            case let .coreAudio(step, status): return "\(step) failed (OSStatus \(status))"
            }
        }
    }

    public init() {}

    deinit {
        if isRecording { _ = stop() }
    }

    public func start() throws {
        guard !isRecording else { return }
        lock.lock()
        samples.removeAll(keepingCapacity: true)
        lock.unlock()
        work.sync {
            pending.removeAll()
            pendingFrames = 0
        }

        let device = try Self.defaultInputDevice()
        let unit = try Self.makeInputUnit(device: device)
        var started = false
        defer { if !started { AudioComponentInstanceDispose(unit) } }

        // Hardware side of the input bus: what the device delivers.
        var hw = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hw, &size),
                  "read input format")
        guard hw.mSampleRate > 0, hw.mChannelsPerFrame > 0 else { throw StartError.noInputDevice }
        let nominal = Self.nominalSampleRate(device)
        guard nominal == 0 || nominal == hw.mSampleRate else {
            throw StartError.formatMismatch(tap: hw.mSampleRate, hardware: nominal)
        }

        // Client side: Float32, non-interleaved, the device's own rate and
        // channels (AUHAL can't resample input). AVAudioConverter does the rest.
        guard let clientFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: hw.mSampleRate,
                                               channels: AVAudioChannelCount(hw.mChannelsPerFrame), interleaved: false),
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(WhisperEngine.sampleRate),
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: clientFormat, to: target)
        else { throw AudioFileLoaderError.conversionFailed }
        var client = clientFormat.streamDescription.pointee
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                                       &client, UInt32(MemoryLayout<AudioStreamBasicDescription>.size)),
                  "set client format")

        var maxFrames: UInt32 = 4096
        size = UInt32(MemoryLayout<UInt32>.size)
        _ = AudioUnitGetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
                                 &maxFrames, &size)
        allocateRenderList(channels: Int(hw.mChannelsPerFrame), frames: max(maxFrames, 4096))

        var callback = AURenderCallbackStruct(
            inputProc: { refCon, flags, timeStamp, bus, frames, _ in
                let recorder = Unmanaged<AudioRecorder>.fromOpaque(refCon).takeUnretainedValue()
                return recorder.render(flags: flags, timeStamp: timeStamp, bus: bus, frames: frames)
            },
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                       &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)),
                  "set input callback")

        self.unit = unit
        self.device = device
        self.deviceFormat = clientFormat
        self.targetFormat = target
        self.converter = converter

        try check(AudioUnitInitialize(unit), "initialize input unit")
        let status = AudioOutputUnitStart(unit)
        guard status == noErr else {
            AudioUnitUninitialize(unit)
            self.unit = nil
            throw StartError.coreAudio("start input unit", status)
        }
        started = true
        isRecording = true
        installListeners()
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
        removeListeners()
        if let unit {
            AudioOutputUnitStop(unit) // synchronous: no IO callback runs after this returns
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }
        unit = nil
        isRecording = false
        work.sync { flushPending() } // queued audio, plus the last partial chunk
        converter = nil
        freeRenderList()

        lock.lock()
        defer { lock.unlock() }
        let captured = samples
        samples = []
        return captured
    }

    // MARK: - IO thread

    private func render(flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                        timeStamp: UnsafePointer<AudioTimeStamp>, bus: UInt32, frames: UInt32) -> OSStatus {
        guard let unit, let list = renderList, frames <= renderCapacity else { return noErr }
        for i in 0 ..< list.count { list[i].mDataByteSize = frames * UInt32(MemoryLayout<Float>.size) }
        let status = AudioUnitRender(unit, flags, timeStamp, bus, frames, list.unsafeMutablePointer)
        guard status == noErr else { return status }
        let n = Int(frames)
        let channels: [[Float]] = list.map { buffer in
            guard let data = buffer.mData else { return [Float](repeating: 0, count: n) }
            return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: n))
        }
        work.async { [weak self] in self?.append(channels: channels, frames: n) }
        return noErr
    }

    // MARK: - Work queue

    private func append(channels: [[Float]], frames: Int) {
        if pending.isEmpty { pending = channels.map { $0 } } else {
            for i in pending.indices where i < channels.count { pending[i].append(contentsOf: channels[i]) }
        }
        pendingFrames += frames
        if pendingFrames >= chunkFrames { flushPending() }
    }

    private func flushPending() {
        defer { pending.removeAll(); pendingFrames = 0 }
        guard pendingFrames > 0, let deviceFormat, let targetFormat, let converter,
              let buffer = AVAudioPCMBuffer(pcmFormat: deviceFormat, frameCapacity: AVAudioFrameCount(pendingFrames)),
              let dst = buffer.floatChannelData else { return }
        buffer.frameLength = AVAudioFrameCount(pendingFrames)
        for (i, channel) in pending.enumerated() where i < Int(deviceFormat.channelCount) {
            channel.withUnsafeBufferPointer { dst[i].update(from: $0.baseAddress!, count: min($0.count, pendingFrames)) }
        }
        process(buffer: buffer, targetFormat: targetFormat, converter: converter)
    }

    private func process(buffer: AVAudioPCMBuffer, targetFormat: AVAudioFormat, converter: AVAudioConverter) {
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

    // MARK: - Setup helpers

    private func check(_ status: OSStatus, _ step: String) throws {
        guard status == noErr else { throw StartError.coreAudio(step, status) }
    }

    private static func defaultInputDevice() throws -> AudioDeviceID {
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
        guard status == noErr, id != kAudioObjectUnknown else { throw StartError.noInputDevice }
        return id
    }

    private static func nominalSampleRate(_ device: AudioDeviceID) -> Double {
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate) == noErr ? rate : 0
    }

    /// An AUHAL unit with input enabled, output disabled, bound to `device`.
    private static func makeInputUnit(device: AudioDeviceID) throws -> AudioUnit {
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                             componentSubType: kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple,
                                             componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &desc) else {
            throw StartError.coreAudio("find HAL unit", -1)
        }
        var made: AudioUnit?
        var status = AudioComponentInstanceNew(component, &made)
        guard status == noErr, let unit = made else { throw StartError.coreAudio("create HAL unit", status) }
        var on: UInt32 = 1, off: UInt32 = 0, dev = device
        let u32 = UInt32(MemoryLayout<UInt32>.size)
        status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, u32)
        if status == noErr {
            status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &off, u32)
        }
        if status == noErr {
            status = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                          &dev, UInt32(MemoryLayout<AudioDeviceID>.size))
        }
        guard status == noErr else {
            AudioComponentInstanceDispose(unit)
            throw StartError.coreAudio("configure HAL unit for input only", status)
        }
        return unit
    }

    private func allocateRenderList(channels: Int, frames: UInt32) {
        freeRenderList()
        let list = AudioBufferList.allocate(maximumBuffers: channels)
        for i in 0 ..< channels {
            let bytes = Int(frames) * MemoryLayout<Float>.size
            list[i] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(bytes),
                                  mData: UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 16))
        }
        renderList = list
        renderCapacity = frames
    }

    private func freeRenderList() {
        guard let list = renderList else { return }
        for buffer in list { buffer.mData?.deallocate() }
        free(list.unsafeMutablePointer)
        renderList = nil
        renderCapacity = 0
    }

    // MARK: - Interruption listeners

    private static let watched: [(device: Bool, selector: AudioObjectPropertySelector)] = [
        (false, kAudioHardwarePropertyDefaultInputDevice),
        (true, kAudioDevicePropertyDeviceIsAlive),
        (true, kAudioDevicePropertyNominalSampleRate),
    ]

    private let listener: AudioObjectPropertyListenerProc = { _, _, _, refCon in
        guard let refCon else { return noErr }
        let recorder = Unmanaged<AudioRecorder>.fromOpaque(refCon).takeUnretainedValue()
        if recorder.isRecording { recorder.onInterruption?() }
        return noErr
    }

    private func installListeners() {
        let refCon = Unmanaged.passUnretained(self).toOpaque()
        for item in Self.watched {
            var address = AudioObjectPropertyAddress(mSelector: item.selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListener(item.device ? device : AudioObjectID(kAudioObjectSystemObject),
                                           &address, listener, refCon)
        }
        listenersInstalled = true
    }

    private func removeListeners() {
        guard listenersInstalled else { return }
        let refCon = Unmanaged.passUnretained(self).toOpaque()
        for item in Self.watched {
            var address = AudioObjectPropertyAddress(mSelector: item.selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListener(item.device ? device : AudioObjectID(kAudioObjectSystemObject),
                                              &address, listener, refCon)
        }
        listenersInstalled = false
    }
}
