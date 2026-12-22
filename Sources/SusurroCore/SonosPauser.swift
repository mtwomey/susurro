import Foundation

/// One Sonos group: the speaker that takes transport commands, and its rooms.
public struct SonosGroup: Sendable, Equatable {
    /// "host:port" of the group coordinator.
    public var coordinator: String
    public var rooms: Set<String>
    public init(coordinator: String, rooms: Set<String>) {
        self.coordinator = coordinator
        self.rooms = rooms
    }
    func contains(room: String) -> Bool {
        rooms.contains { $0.compare(room, options: .caseInsensitive) == .orderedSame }
    }
}

public enum SonosError: Error, Equatable {
    /// The speaker answered and refused the command, so nothing changed.
    case rejected(status: Int, code: String?)
    /// No usable answer. The speaker may or may not have acted.
    case unreachable(String)
    case badResponse
}

/// What `SonosPauser` needs from the speakers. Hosts are "host:port".
public protocol SonosSpeakers: Sendable {
    func discover() async -> [String]
    func groups(from host: String) async throws -> [SonosGroup]
    /// UPnP TransportState: PLAYING, PAUSED_PLAYBACK, STOPPED, TRANSITIONING.
    func state(of host: String) async throws -> String
    func pause(_ host: String) async throws
    func play(_ host: String) async throws
}

/// Pauses one Sonos room (with its whole group) while Susurro records and
/// resumes it shortly afterwards (BEA-948). Hidden setting, off unless
/// `pauseSonosRoom` names a room; when off, nothing here touches the network.
///
/// `recordingStarted`/`recordingEnded` only note what is wanted and return.
/// A single worker task compares that with what was done and sends one command
/// at a time, so Play can never overtake Pause. Failures are only logged.
public final class SonosPauser: @unchecked Sendable {
    private let room: @Sendable () -> String?
    private let speakers: any SonosSpeakers
    private let resumeDelay: TimeInterval
    /// Holds shorter than this are flagged in the log, to help decide whether
    /// a hold threshold is worth having.
    static let shortHold: TimeInterval = 0.5

    // Guarded by `lock`.
    private let lock = NSLock()
    private var recording = false
    private var checkedThisRecording = false
    private var activeRoom = ""
    private var pressedAt = 0.0
    private var resumeAt = 0.0
    private var working = false
    private var sleeper: Task<Void, Never>?
    private var idleWaiters: [DispatchSemaphore] = []
    private var pausesSent = 0
    private var pausesAtPress = 0
    /// The coordinator we paused, nil when we owe nobody a Play.
    private var paused: String?

    /// Last known coordinator. Used only by the worker.
    private var coordinator: (room: String, host: String)?

    public init(room: @escaping @Sendable () -> String?, speakers: any SonosSpeakers,
                resumeDelay: TimeInterval = 1.0) {
        self.room = room
        self.speakers = speakers
        self.resumeDelay = resumeDelay
    }

    private static func now() -> Double { ProcessInfo.processInfo.systemUptime }
    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    // MARK: - Events (any thread, never block)

    /// Find the room ahead of the first dictation, so its pause is quick and
    /// macOS asks for local network access at launch, not mid-sentence.
    public func prepare() {
        guard let name = room() else { return }
        locked {
            guard !working, !recording else { return }
            working = true
            Task.detached(priority: .utility) { [self] in
                // The first Bonjour answers after launch can take several seconds.
                for _ in 1...3 where locked({ !recording }) {
                    if await findCoordinator(room: name) != nil { break }
                }
                await work()
            }
        }
    }

    public func recordingStarted() {
        guard let name = room() else { return }
        locked {
            recording = true
            checkedThisRecording = false
            activeRoom = name
            pressedAt = Self.now()
            pausesAtPress = pausesSent
            kick()
        }
    }

    /// Safe to call more than once, and when nothing was started.
    public func recordingEnded() {
        locked {
            guard recording else { return }
            recording = false
            let held = Self.now() - pressedAt
            resumeAt = Self.now() + resumeDelay
            if held < Self.shortHold {
                Log.sonos.event("short press \(Int(held * 1000)) ms, pause sent before release=\(pausesSent > pausesAtPress)")
            }
            kick()
        }
    }

    /// App is quitting: resume now if we owe it. Blocks at most `timeout`, and
    /// not at all when there is nothing to finish.
    public func finishBeforeQuit(timeout: TimeInterval = 2) {
        let done = DispatchSemaphore(value: 0)
        let wait: Bool = locked {
            recording = false
            resumeAt = 0
            // Working without a debt is a lookup or a pause not yet sent.
            // The pause is dropped once `recording` is false.
            guard working || paused != nil else { return false }
            idleWaiters.append(done)
            kick()
            return true
        }
        if wait, done.wait(timeout: .now() + timeout) == .timedOut {
            Log.sonos.failure("quit before the speaker answered")
        }
    }

    // MARK: - Worker

    /// Call with `lock` held.
    private func kick() {
        sleeper?.cancel()
        guard !working else { return }
        working = true
        Task.detached(priority: .userInitiated) { [self] in await work() }
    }

    private enum Step { case pause(String), sleep(Task<Void, Never>), resume(String), idle }

    private func nextStep() -> Step {
        locked {
            sleeper = nil
            if recording, !checkedThisRecording {
                checkedThisRecording = true
                return .pause(activeRoom)
            }
            if !recording, let paused {
                let left = resumeAt - Self.now()
                guard left > 0 else { return .resume(paused) }
                let nap = Task { () -> Void in try? await Task.sleep(for: .seconds(left)) }
                sleeper = nap
                return .sleep(nap)
            }
            working = false
            idleWaiters.forEach { $0.signal() }
            idleWaiters = []
            return .idle
        }
    }

    private func work() async {
        while true {
            switch nextStep() {
            case .pause(let room): await pause(room)
            case .sleep(let nap): await nap.value
            case .resume(let host): await resume(host)
            case .idle: return
            }
        }
    }

    private static func isPlaying(_ state: String) -> Bool { state == "PLAYING" || state == "TRANSITIONING" }

    private func pause(_ room: String) async {
        for attempt in 1...2 {
            guard let (host, state) = await currentState(room: room) else { return }
            guard Self.isPlaying(state) else {
                Log.sonos.event("nothing to pause (\(state))")
                return
            }
            // Take on the debt before sending: if the answer is lost the
            // speaker may still have paused. Skip it all if already released.
            let before: String?? = locked {
                guard recording else { return nil }
                let old = paused
                paused = host
                pausesSent += 1
                return .some(old)
            }
            guard let before else {
                Log.sonos.event("released before the pause was sent; skipped")
                return
            }
            do {
                try await speakers.pause(host)
                let ms = locked { Int((Self.now() - pressedAt) * 1000) }
                Log.sonos.event("paused, \(ms) ms after the key press")
                return
            } catch {
                if case SonosError.rejected = error { locked { paused = before } }
                Log.sonos.failure("pause failed (attempt \(attempt)): \(error)")
                coordinator = nil
            }
        }
    }

    private func resume(_ pausedHost: String) async {
        var host = pausedHost
        let room = locked { activeRoom }
        for attempt in 1...2 {
            do {
                if try await speakers.state(of: host) == "PLAYING" {
                    Log.sonos.event("already playing; no resume needed")
                    break
                }
                // A new dictation got in first: keep the music paused.
                guard locked({ !recording }) else { return }
                try await speakers.play(host)
                Log.sonos.event("resumed")
                break
            } catch {
                Log.sonos.failure("resume failed (attempt \(attempt)): \(error)")
                // The group may have a new coordinator.
                guard attempt == 1, let found = await findCoordinator(room: room) else { break }
                host = found
            }
        }
        // Give up after a failure too: a debt kept for later could start
        // music long after the fact.
        locked { paused = nil }
    }

    /// The room's coordinator and its state. The grouping is re-read every
    /// time, alongside the state so it costs no extra round trip: a stale
    /// coordinator could otherwise pause a different room without any error.
    private func currentState(room: String) async -> (host: String, state: String)? {
        if let known = coordinator, known.room == room {
            async let groups = speakers.groups(from: known.host)
            async let state = speakers.state(of: known.host)
            if let group = try? await groups.first(where: { $0.contains(room: room) }) {
                if group.coordinator == known.host, let state = try? await state { return (known.host, state) }
                if group.coordinator != known.host {
                    coordinator = (room, group.coordinator)
                    if let state = try? await speakers.state(of: group.coordinator) { return (group.coordinator, state) }
                }
            }
        }
        guard let host = await findCoordinator(room: room) else { return nil }
        do { return (host, try await speakers.state(of: host)) } catch {
            Log.sonos.failure("state check failed: \(error)")
            return nil
        }
    }

    private func findCoordinator(room: String) async -> String? {
        coordinator = nil
        let hosts = await speakers.discover()
        let speakers = self.speakers
        // Any speaker knows the whole household; ask all, take the first match.
        let found = await withTaskGroup(of: String?.self) { tasks -> String? in
            for host in hosts {
                tasks.addTask {
                    try? await speakers.groups(from: host).first { $0.contains(room: room) }?.coordinator
                }
            }
            for await match in tasks {
                if let match { tasks.cancelAll(); return match }
            }
            return nil
        }
        guard let found else {
            Log.sonos.failure("room not found (\(hosts.count) speakers answered discovery)")
            return nil
        }
        coordinator = (room, found)
        return found
    }
}
