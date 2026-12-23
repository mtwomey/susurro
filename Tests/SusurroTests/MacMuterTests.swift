import Foundation
import Testing
@testable import SusurroCore

/// In-memory output devices: records every change, counts every access.
private final class FakeOutput: OutputDevices, @unchecked Sendable {
    struct Device { var muted: Bool? = false; var volumes: [UInt32: Float] = [0: 0.4]; var present = true }
    private let lock = NSLock()
    private var _devices = ["speakers": Device(), "airpods": Device()]
    private var _current: String? = "speakers"
    private var _log: [String] = []
    private var _touches = 0
    private var _call = false
    private var _refuseUnmute = false
    private var handlers: [@Sendable () -> Void] = []

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    private func touch<T>(_ body: () -> T) -> T { locked { _touches += 1; return body() } }

    // For the tests: things that happen outside Susurro.
    var log: [String] { locked { _log } }
    var touches: Int { locked { _touches } }
    var current: String? { get { locked { _current } } set { locked { _current = newValue } } }
    var call: Bool { get { locked { _call } } set { locked { _call = newValue } } }
    var refuseUnmute: Bool { get { locked { _refuseUnmute } } set { locked { _refuseUnmute = newValue } } }
    subscript(uid: String) -> Device {
        get { locked { _devices[uid]! } }
        set {
            let moved = locked { defer { _devices[uid] = newValue }; return _devices[uid]!.present != newValue.present }
            if moved { locked { handlers }.forEach { $0() } }
        }
    }

    func defaultOutput() -> String? { touch { _current } }
    func isPresent(_ uid: String) -> Bool { touch { _devices[uid]?.present ?? false } }
    func isMuted(_ uid: String) -> Bool? { touch { _devices[uid]!.present ? _devices[uid]!.muted : nil } }
    func setMuted(_ uid: String, _ muted: Bool) -> Bool {
        touch {
            guard _devices[uid]!.present, muted || !_refuseUnmute else { return false }
            _log.append("\(muted ? "mute" : "unmute") \(uid)")
            _devices[uid]!.muted = muted
            return true
        }
    }
    func volumes(_ uid: String) -> [UInt32: Float] { touch { _devices[uid]!.volumes } }
    func setVolumes(_ uid: String, _ volumes: [UInt32: Float]) -> Bool {
        touch {
            _log.append("volume \(uid)")
            _devices[uid]!.volumes.merge(volumes) { $1 }
            return true
        }
    }
    func otherMicrophoneUser() -> String? { touch { _call ? "call.app" : nil } }
    func onDevicesChanged(_ handler: @escaping @Sendable () -> Void) { touch { handlers.append(handler) } }
}

@Suite final class MacMuterTests {
    private let output = FakeOutput()
    private let suite = "MacMuterTests-\(UUID().uuidString)"
    private let defaults: UserDefaults
    init() { defaults = UserDefaults(suiteName: suite)! }
    deinit { defaults.removePersistentDomain(forName: suite) }

    private func makeMuter(on: Bool = true, delay: Double = 0.2) -> MacMuter {
        MacMuter(isOn: { on }, output: output, defaults: defaults, resumeDelay: delay, recheckInterval: 0.02)
    }
    private var hasMarker: Bool { defaults.data(forKey: MacMuter.markerKey) != nil }
    private func wait(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }
    private func until(_ what: String, _ condition: () -> Bool) async {
        for _ in 0..<300 where !condition() { await wait(0.01) }
        #expect(condition(), "timed out: \(what)")
    }
    private func startMuted(_ m: MacMuter, _ uid: String = "speakers") async {
        m.recordingStarted()
        await until("muted") { output[uid].muted == true }
    }

    @Test func offTouchesNothing() async {
        let m = makeMuter(on: false)
        m.prepare()
        m.recordingStarted()
        await wait(0.1)
        m.recordingEnded()
        await wait(0.3)
        m.finishBeforeQuit()
        #expect(output.touches == 0)
        #expect(!hasMarker)
    }

    @Test func mutesThenRestoresAfterTheDelay() async {
        let m = makeMuter()
        await startMuted(m)
        #expect(hasMarker)
        await wait(0.3)
        #expect(output.log == ["mute speakers"])   // stays muted while recording
        m.recordingEnded()
        await wait(0.08)
        #expect(output.log == ["mute speakers"])   // and during the delay
        await until("restored") { output.log == ["mute speakers", "unmute speakers"] }
        await until("marker gone") { !hasMarker }
        #expect(output["speakers"].volumes == [0: 0.4])
    }

    @Test func instantTapsEndUnmuted() async {
        let m = makeMuter(delay: 0)
        for _ in 0..<50 { m.recordingStarted(); m.recordingEnded() }
        await wait(0.2)
        m.finishBeforeQuit()
        #expect(output["speakers"].muted == false)
        #expect(!hasMarker)
    }

    @Test func backToBackDictationStaysMuted() async {
        let m = makeMuter(delay: 0.3)
        await startMuted(m)
        m.recordingEnded()
        await wait(0.1)
        m.recordingStarted()
        await wait(0.5)
        #expect(output.log == ["mute speakers"])
        m.recordingEnded()
        await until("restored") { output.log == ["mute speakers", "unmute speakers"] }
    }

    @Test func alreadyMutedStaysMuted() async {
        output["speakers"].muted = true
        let m = makeMuter(delay: 0.05)
        m.recordingStarted()
        await wait(0.1)
        m.recordingEnded()
        await wait(0.2)
        #expect(output.log.isEmpty)
        #expect(output["speakers"].muted == true)
    }

    /// Muted by the user beforehand, unmuted by the user mid-dictation.
    @Test func unmutingAnAlreadyMutedDeviceSticks() async {
        output["speakers"].muted = true
        let m = makeMuter(delay: 0.05)
        m.recordingStarted()
        await wait(0.1)
        output["speakers"].muted = false
        await wait(0.1)
        m.recordingEnded()
        await wait(0.2)
        #expect(output.log.isEmpty)
    }

    @Test(arguments: [false, true])
    func userUnmuteWins(thenMutesAgain: Bool) async {
        let m = makeMuter(delay: 0.05)
        await startMuted(m)
        output["speakers"].muted = false
        await until("noticed") { !hasMarker }
        if thenMutesAgain { output["speakers"].muted = true }
        await wait(0.1)
        m.recordingEnded()
        await wait(0.2)
        #expect(output.log == ["mute speakers"])
        #expect(output["speakers"].muted == thenMutesAgain)
        // The next dictation starts afresh.
        output["speakers"].muted = false
        await startMuted(m)
    }

    @Test func volumeChangedWhileMutedIsKept() async {
        let m = makeMuter(delay: 0.05)
        await startMuted(m)
        output["speakers"].volumes = [0: 0.7]
        m.recordingEnded()
        await until("restored") { output["speakers"].muted == false }
        #expect(output["speakers"].volumes == [0: 0.7])
    }

    @Test func deviceSwitchRestoresTheOldAndMutesTheNew() async {
        let m = makeMuter(delay: 0.05)
        await startMuted(m)
        output.current = "airpods"
        await until("switched") { output["airpods"].muted == true }
        #expect(output["speakers"].muted == false)
        m.recordingEnded()
        await until("restored") { output["airpods"].muted == false }
        #expect(output.log == ["mute speakers", "unmute speakers", "mute airpods", "unmute airpods"])
        await until("marker gone") { !hasMarker }
    }

    /// AirPods go away while muted: unmute them when they are back.
    @Test func vanishedDeviceIsRestoredWhenItReturns() async {
        output.current = "airpods"
        let m = makeMuter(delay: 0.05)
        await startMuted(m, "airpods")
        output["airpods"].present = false
        output.current = "speakers"
        await until("speakers muted") { output["speakers"].muted == true }
        m.recordingEnded()
        await until("speakers restored") { output["speakers"].muted == false }
        #expect(hasMarker)
        output["airpods"].present = true
        await until("airpods restored") { output["airpods"].muted == false }
        await until("marker gone") { !hasMarker }
    }

    @Test func volumeFallbackWithoutMute() async {
        output["speakers"].muted = nil
        output["speakers"].volumes = [1: 0.3, 2: 0.5]
        let m = makeMuter(delay: 0.05)
        m.recordingStarted()
        await until("zeroed") { output["speakers"].volumes == [1: 0, 2: 0] }
        m.recordingEnded()
        await until("restored") { output["speakers"].volumes == [1: 0.3, 2: 0.5] }
    }

    @Test func volumeFallbackKeepsTheUsersChange() async {
        output["speakers"].muted = nil
        let m = makeMuter(delay: 0.05)
        m.recordingStarted()
        await until("zeroed") { output["speakers"].volumes == [0: 0] }
        output["speakers"].volumes = [0: 0.2]
        m.recordingEnded()
        await wait(0.2)
        #expect(output["speakers"].volumes == [0: 0.2])
        #expect(!hasMarker)
    }

    @Test func noControlsMeansNoChange() async {
        output["speakers"].muted = nil
        output["speakers"].volumes = [:]
        let m = makeMuter(delay: 0.05)
        m.recordingStarted()
        await wait(0.1)
        m.recordingEnded()
        await wait(0.1)
        #expect(output.log.isEmpty)
        #expect(!hasMarker)
    }

    /// The first muter "crashes" (is never told to end); the next launch
    /// restores, also when the setting has been switched off since.
    @Test(arguments: [true, false])
    func crashIsUndoneAtTheNextLaunch(settingOn: Bool) async {
        let marker: Data? = await {
            let m = makeMuter()
            await startMuted(m)
            let saved = defaults.data(forKey: MacMuter.markerKey)
            m.finishBeforeQuit()
            return saved
        }()
        output["speakers"].muted = true
        defaults.set(marker, forKey: MacMuter.markerKey)
        let m = makeMuter(on: settingOn)
        m.prepare()
        await until("restored") { output["speakers"].muted == false }
        await until("marker gone") { !hasMarker }
    }

    @Test func failedUnmuteIsRetriedAtTheNextLaunch() async {
        let m = makeMuter(delay: 0.02)
        await startMuted(m)
        output.refuseUnmute = true
        m.recordingEnded()
        await wait(0.2)
        #expect(hasMarker)
        output.refuseUnmute = false
        makeMuter().prepare()
        await until("restored") { output["speakers"].muted == false }
    }

    @Test(arguments: [true, false])
    func quitRestoresAtOnce(whileRecording: Bool) async {
        let m = makeMuter(delay: 30)
        await startMuted(m)
        if !whileRecording { m.recordingEnded() }
        m.finishBeforeQuit()
        #expect(output["speakers"].muted == false)
        #expect(!hasMarker)
    }

    @Test func neverMutesDuringACall() async {
        output.call = true
        let m = makeMuter(delay: 0.05)
        m.recordingStarted()
        await wait(0.1)
        output.call = false   // not even if the call ends mid-dictation
        await wait(0.1)
        m.recordingEnded()
        #expect(output.log.isEmpty)
    }

    @Test func callStartingMidDictationUnmutes() async {
        let m = makeMuter(delay: 30)
        await startMuted(m)
        output.call = true
        await until("restored") { output["speakers"].muted == false }
        output.call = false
        await wait(0.1)
        #expect(output.log == ["mute speakers", "unmute speakers"])
    }

    /// Each setting works without the other, and both together.
    @Test(arguments: [(true, false), (false, true), (true, true)])
    func settingsAreIndependent(mac: Bool, sonos: Bool) async {
        let speakers = FakeSpeakers()
        let both: [QuietWhileRecording] = [
            makeMuter(on: mac, delay: 0.05),
            SonosPauser(room: { sonos ? "Den" : nil }, speakers: speakers, resumeDelay: 0.05),
        ]
        both.forEach { $0.prepare() }
        both.forEach { $0.recordingStarted() }
        await until("quiet") { output.log.count == (mac ? 1 : 0) && speakers.commands.count == (sonos ? 1 : 0) }
        both.forEach { $0.recordingEnded() }
        await until("restored") { output.log.count == (mac ? 2 : 0) && speakers.commands.count == (sonos ? 2 : 0) }
        both.forEach { $0.finishBeforeQuit() }
        if !mac { #expect(output.touches == 0) }
        if !sonos { #expect(speakers.log.isEmpty) }
    }
}
