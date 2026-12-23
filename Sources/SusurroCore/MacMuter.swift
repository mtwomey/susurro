import Foundation

/// What Susurro changed on an output device, so it can be undone.
public enum OutputChange: Codable, Equatable, Sendable {
    case muted
    /// The device has no mute control: volumes before they went to 0, by channel.
    case volumes([UInt32: Float])
}

/// What `MacMuter` needs from the audio system. Devices are named by UID,
/// which survives reconnects and relaunches.
public protocol OutputDevices: Sendable {
    func defaultOutput() -> String?
    func isPresent(_ uid: String) -> Bool
    /// nil when the device has no mute control that can be set.
    func isMuted(_ uid: String) -> Bool?
    func setMuted(_ uid: String, _ muted: Bool) -> Bool
    /// The volumes that can be set, by channel; empty when there are none.
    func volumes(_ uid: String) -> [UInt32: Float]
    func setVolumes(_ uid: String, _ volumes: [UInt32: Float]) -> Bool
    /// Another app with the microphone running (a call), nil when there is none.
    func otherMicrophoneUser() -> String?
    /// Call `handler` whenever a device appears or disappears, from now on.
    func onDevicesChanged(_ handler: @escaping @Sendable () -> Void)
}

/// Mutes this Mac's own sound output while Susurro records and unmutes it
/// shortly afterwards (BEA-949). Hidden setting, off unless
/// `muteMacWhileDictating` is true; when off, no audio device is touched.
///
/// - The mute flag is used, so the volume never changes. Only devices without
///   one get their volume set to 0 and back.
/// - Only what Susurro muted is unmuted. If the user unmutes while dictating,
///   that wins for the rest of the recording.
/// - While another app uses the microphone (a call), nothing is muted, and a
///   call that starts mid-recording unmutes.
/// - A mute outlives the process, so it is noted in the defaults before it is
///   made, and undone at the next launch if need be.
public final class MacMuter: QuietWhileRecording, @unchecked Sendable {
    static let markerKey = "muteMacRestore"

    private let isOn: @Sendable () -> Bool
    private let output: any OutputDevices
    private let defaults: UserDefaults
    private let interval: TimeInterval

    /// The device we muted for this recording. Guarded by the lock.
    private var held: (uid: String, change: OutputChange)?

    // Used only by the worker.
    private var decidedFor: String?
    private var userTook: Set<String> = []
    private var onCall = false
    private var watchingDevices = false

    public init(isOn: @escaping @Sendable () -> Bool, output: any OutputDevices, defaults: UserDefaults = .standard,
                resumeDelay: TimeInterval = 1.0, recheckInterval: TimeInterval = 0.5) {
        self.isOn = isOn
        self.output = output
        self.defaults = defaults
        interval = recheckInterval
        super.init(resumeDelay: resumeDelay)
    }

    /// Undo a mute left behind by a crash, also when the setting is now off.
    /// When it is on, also make the slow first audio queries now, so the first
    /// dictation is muted as quickly as the rest.
    public override func prepare() {
        if isOn() || !marker.isEmpty { requestChores() }
    }

    override func willStart() -> Bool { isOn() }
    override var owes: Bool { held != nil }
    override var recheckInterval: TimeInterval? { interval }
    override func quitTimedOut() { Log.macAudio.failure("quit before the output was restored") }

    // MARK: - Steps

    override func engage() async {
        decidedFor = nil
        userTook = []
        onCall = false
        restoreLeftovers()
        // Still muted from a dictation a moment ago: keep it, unless the user unmuted.
        if let held = locked({ held }), output.isPresent(held.uid), !isStillQuiet(held) { forget(held.uid) }
        check()
    }

    override func recheck() async { check() }

    override func release() async {
        guard let held = locked({ recording ? nil : held }) else { return }
        restore(held.uid, held.change)
    }

    override func chores() async {
        restoreLeftovers()
        if isOn(), let uid = output.defaultOutput() { _ = (output.isMuted(uid), output.otherMicrophoneUser()) }
    }

    /// At the start and every `recheckInterval` while recording.
    private func check() {
        guard !onCall else { return }
        if let app = output.otherMicrophoneUser() {
            onCall = true
            Log.macAudio.event("\(app) is using the microphone; not muting")
            if let held = locked({ held }) { restore(held.uid, held.change) }
            return
        }
        if let held = locked({ held }), output.isPresent(held.uid), !isStillQuiet(held) {
            Log.macAudio.event("unmuted by someone else; leaving it alone")
            userTook.insert(held.uid)
            forget(held.uid)
        }
        // Decide once per device, so a device the user unmutes stays unmuted.
        guard let uid = output.defaultOutput(), uid != decidedFor else { return }
        decidedFor = uid
        if let held = locked({ held }) {
            if held.uid == uid { return }
            Log.macAudio.event("output device changed")
            restore(held.uid, held.change)
        }
        if !userTook.contains(uid) { mute(uid) }
    }

    private func mute(_ uid: String) {
        let change: OutputChange
        if let muted = output.isMuted(uid) {
            guard !muted else { return Log.macAudio.event("already muted; leaving it alone") }
            change = .muted
        } else {
            let volumes = output.volumes(uid)
            guard !volumes.isEmpty else { return Log.macAudio.event("this output has no mute or volume control") }
            guard volumes.values.contains(where: { $0 > 0 }) else {
                return Log.macAudio.event("volume already 0; leaving it alone")
            }
            change = .volumes(volumes)
        }
        // Take on the debt before the change. Skip it all if already released.
        guard locked({
            guard recording else { return false }
            held = (uid, change)
            return true
        }) else { return }
        note(uid, change)
        let done: Bool
        switch change {
        case .muted: done = output.setMuted(uid, true)
        case .volumes(let volumes): done = output.setVolumes(uid, volumes.mapValues { _ in 0 })
        }
        guard done else {
            Log.macAudio.failure("mute failed")
            // It may have half worked.
            return restore(uid, change)
        }
        let ms = locked { Int((Self.now() - pressedAt) * 1000) }
        Log.macAudio.event("\(change == .muted ? "muted" : "volume set to 0"), \(ms) ms after the key press")
    }

    private func isStillQuiet(_ held: (uid: String, change: OutputChange)) -> Bool {
        switch held.change {
        case .muted: return output.isMuted(held.uid) ?? true
        case .volumes: return output.volumes(held.uid).values.allSatisfy { $0 == 0 }
        }
    }

    /// Undo one change. If the device is gone or refuses, the note stays for
    /// when it is back, the next dictation or the next launch.
    private func restore(_ uid: String, _ change: OutputChange) {
        locked { if held?.uid == uid { held = nil } }
        guard output.isPresent(uid) else {
            Log.macAudio.event("muted output is gone; will unmute it when it is back")
            watchDevices()
            return
        }
        let done: Bool
        switch change {
        case .muted:
            done = output.setMuted(uid, false) || output.setMuted(uid, false)
        case .volumes(let before):
            // A channel that is no longer 0 was changed by the user.
            let now = output.volumes(uid)
            let zeroed = before.filter { now[$0.key] == 0 }
            done = zeroed.isEmpty || output.setVolumes(uid, zeroed) || output.setVolumes(uid, zeroed)
        }
        guard done else { return Log.macAudio.failure("unmute failed; will try again") }
        note(uid, nil)
        Log.macAudio.event("restored")
    }

    private func restoreLeftovers() {
        let current = locked { held?.uid }
        for (uid, change) in marker where uid != current { restore(uid, change) }
    }

    private func forget(_ uid: String) {
        locked { if held?.uid == uid { held = nil } }
        note(uid, nil)
    }

    private func watchDevices() {
        guard !watchingDevices else { return }
        watchingDevices = true
        output.onDevicesChanged { [weak self] in
            guard let self, !self.marker.isEmpty else { return }
            self.requestChores()
        }
    }

    // MARK: - Marker

    private var marker: [String: OutputChange] {
        guard let data = defaults.data(forKey: Self.markerKey) else { return [:] }
        return (try? JSONDecoder().decode([String: OutputChange].self, from: data)) ?? [:]
    }

    private func note(_ uid: String, _ change: OutputChange?) {
        var all = marker
        all[uid] = change
        if all.isEmpty {
            defaults.removeObject(forKey: Self.markerKey)
        } else {
            defaults.set(try? JSONEncoder().encode(all), forKey: Self.markerKey)
        }
        // Out of this process before the mute, in case we crash.
        defaults.synchronize()
    }
}
