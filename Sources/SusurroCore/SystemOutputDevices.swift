import CoreAudio
import Foundation

/// `OutputDevices` on CoreAudio. Property calls only, no audio is opened.
public struct SystemOutputDevices: OutputDevices {
    public init() {}

    private static let system = AudioObjectID(kAudioObjectSystemObject)

    private static func address(_ selector: AudioObjectPropertySelector,
                                _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                                _ element: UInt32 = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    private static func read<T: BitwiseCopyable>(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, _ initial: T) -> T? {
        var address = address, value = initial, size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector), text: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &text) == noErr else { return nil }
        return text?.takeRetainedValue() as String?
    }

    private static func write<T: BitwiseCopyable>(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, _ value: T) -> Bool {
        var address = address, value = value
        return AudioObjectSetPropertyData(object, &address, 0, nil, UInt32(MemoryLayout<T>.size), &value) == noErr
    }

    private static func isSettable(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress) -> Bool {
        var address = address, settable = DarwinBoolean(false)
        return AudioObjectHasProperty(object, &address)
            && AudioObjectIsPropertySettable(object, &address, &settable) == noErr && settable.boolValue
    }

    private static func device(_ uid: String) -> AudioObjectID? {
        var address = address(kAudioHardwarePropertyTranslateUIDToDevice)
        var name = uid as CFString, id = AudioObjectID(kAudioObjectUnknown), size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafePointer(to: &name) {
            AudioObjectGetPropertyData(system, &address, UInt32(MemoryLayout<CFString>.size), $0, &size, &id)
        }
        return status == noErr && id != kAudioObjectUnknown ? id : nil
    }

    public func defaultOutput() -> String? {
        guard let id = Self.read(Self.system, Self.address(kAudioHardwarePropertyDefaultOutputDevice), AudioObjectID(0)),
              id != kAudioObjectUnknown else { return nil }
        return Self.string(id, kAudioDevicePropertyDeviceUID)
    }

    public func isPresent(_ uid: String) -> Bool { Self.device(uid) != nil }

    private static let mute = address(kAudioDevicePropertyMute, kAudioDevicePropertyScopeOutput)

    public func isMuted(_ uid: String) -> Bool? {
        guard let id = Self.device(uid), Self.isSettable(id, Self.mute) else { return nil }
        return Self.read(id, Self.mute, UInt32(0)).map { $0 != 0 }
    }

    public func setMuted(_ uid: String, _ muted: Bool) -> Bool {
        guard let id = Self.device(uid) else { return false }
        return Self.write(id, Self.mute, UInt32(muted ? 1 : 0))
    }

    private static func volume(_ channel: UInt32) -> AudioObjectPropertyAddress {
        address(kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyScopeOutput, channel)
    }

    /// The main volume, or one per channel on devices without it.
    public func volumes(_ uid: String) -> [UInt32: Float] {
        guard let id = Self.device(uid) else { return [:] }
        let channels: [UInt32] = Self.isSettable(id, Self.volume(0)) ? [0] : (1...32).filter { Self.isSettable(id, Self.volume($0)) }
        return channels.reduce(into: [:]) { $0[$1] = Self.read(id, Self.volume($1), Float(0)) }
    }

    public func setVolumes(_ uid: String, _ volumes: [UInt32: Float]) -> Bool {
        guard let id = Self.device(uid) else { return false }
        return volumes.reduce(true) { ok, one in Self.write(id, Self.volume(one.key), one.value) && ok }
    }

    /// Siri's "Hey Siri" listener holds the microphone all the time.
    static let alwaysListening: Set<String> = ["com.apple.CoreSpeech"]

    /// Another process with microphone input running, nil when there is none.
    /// Anything unknown counts: not muting is the safe mistake.
    public func otherMicrophoneUser() -> String? {
        Self.microphoneUsers().first { !Self.alwaysListening.contains($0) }
    }

    /// Bundle IDs (or pids) of all other processes with input running.
    static func microphoneUsers() -> [String] {
        var address = address(kAudioHardwarePropertyProcessObjectList), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return [] }
        return objects.prefix(Int(size) / MemoryLayout<AudioObjectID>.size).compactMap { object in
            guard read(object, Self.address(kAudioProcessPropertyIsRunningInput), UInt32(0)) == 1,
                  let pid = read(object, Self.address(kAudioProcessPropertyPID), pid_t(0)), pid != getpid() else { return nil }
            let name = string(object, kAudioProcessPropertyBundleID) ?? ""
            return name.isEmpty ? "pid \(pid)" : name
        }
    }

    public func onDevicesChanged(_ handler: @escaping @Sendable () -> Void) {
        var address = Self.address(kAudioHardwarePropertyDevices)
        AudioObjectAddPropertyListenerBlock(Self.system, &address, .global(qos: .utility)) { _, _ in handler() }
    }
}
