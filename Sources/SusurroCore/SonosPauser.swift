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

/// The answer to one search for speakers.
public struct SonosSearch: Sendable, Equatable {
    /// "host:port" of each speaker.
    public var hosts: [String]
    /// macOS refused the search: local network access is off or not answered yet.
    public var blocked: Bool
    public init(hosts: [String], blocked: Bool = false) {
        self.hosts = hosts
        self.blocked = blocked
    }
}

/// What Susurro needs from the speakers. Hosts are "host:port".
public protocol SonosSpeakers: Sendable {
    func search() async -> SonosSearch
    func groups(from host: String) async throws -> [SonosGroup]
    /// UPnP TransportState: PLAYING, PAUSED_PLAYBACK, STOPPED, TRANSITIONING.
    func state(of host: String) async throws -> String
    func pause(_ host: String) async throws
    func play(_ host: String) async throws
}

/// Pauses one Sonos room (with its whole group) while Susurro records and
/// resumes it shortly afterwards (BEA-948). Off unless `room` gives a name;
/// when off, nothing here touches the network.
/// Timing and ordering come from `QuietWhileRecording`.
public final class SonosPauser: QuietWhileRecording, @unchecked Sendable {
    private let room: @Sendable () -> String?
    private let speakers: any SonosSpeakers
    /// Holds shorter than this are flagged in the log, to help decide whether
    /// a hold threshold is worth having.
    static let shortHold: TimeInterval = 0.5

    // Guarded by the lock.
    private var activeRoom = ""
    private var pausesSent = 0
    private var pausesAtPress = 0
    /// The coordinator we paused and for which room, nil when we owe nobody a Play.
    private var paused: (host: String, room: String)?

    /// Last known coordinator. Used only by the worker.
    private var coordinator: (room: String, host: String)?

    public init(room: @escaping @Sendable () -> String?, speakers: any SonosSpeakers,
                resumeDelay: TimeInterval = 1.0) {
        self.room = room
        self.speakers = speakers
        super.init(resumeDelay: resumeDelay)
    }

    /// Find the room ahead of the first dictation, so its pause is quick and
    /// macOS asks for local network access at launch, not mid-sentence.
    public override func prepare() {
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

    override func willStart() -> Bool {
        guard let name = room() else { return false }
        activeRoom = name
        pausesAtPress = pausesSent
        return true
    }
    override func didEnd(held: TimeInterval) {
        if held < Self.shortHold {
            Log.sonos.event("short press \(Int(held * 1000)) ms, pause sent before release=\(pausesSent > pausesAtPress)")
        }
    }
    override func quitTimedOut() { Log.sonos.failure("quit before the speaker answered") }
    override var owes: Bool { paused != nil }
    override func engage() async {
        let (room, debt) = locked { (activeRoom, paused) }
        // Another room was picked before the last one resumed: settle that first.
        if let debt, debt.room != room { await resume(debt.host, room: debt.room, evenIfRecording: true) }
        await pause(room)
    }
    override func release() async {
        if let debt = locked({ paused }) { await resume(debt.host, room: debt.room) }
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
            let before: (host: String, room: String)?? = locked {
                guard recording else { return nil }
                let old = paused
                paused = (host, room)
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

    private func resume(_ pausedHost: String, room: String, evenIfRecording: Bool = false) async {
        var host = pausedHost
        for attempt in 1...2 {
            do {
                if try await speakers.state(of: host) == "PLAYING" {
                    Log.sonos.event("already playing; no resume needed")
                    break
                }
                // A new dictation got in first: keep the music paused.
                guard evenIfRecording || locked({ !recording }) else { return }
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
        let hosts = await speakers.search().hosts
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
