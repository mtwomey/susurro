import Foundation
import Network
import Testing
@testable import SusurroCore

/// In-memory speakers: records every request, with controllable replies.
final class FakeSpeakers: SonosSpeakers, @unchecked Sendable {
    private let lock = NSLock()
    private var _log: [String] = []
    private var _groups = [SonosGroup(coordinator: "a:1400", rooms: ["Den"])]
    private var _states = ["a:1400": "PLAYING"]
    private var _offline: Set<String> = []
    private var _pauseDelay = 0.0
    private var _loseNextPauseReply = false

    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    var log: [String] { locked { _log } }
    /// Only the commands that change something.
    var commands: [String] { log.filter { $0.hasPrefix("pause") || $0.hasPrefix("play") } }
    var groupList: [SonosGroup] { get { locked { _groups } } set { locked { _groups = newValue } } }
    var states: [String: String] { get { locked { _states } } set { locked { _states = newValue } } }
    var offline: Set<String> { get { locked { _offline } } set { locked { _offline = newValue } } }
    var pauseDelay: Double { get { locked { _pauseDelay } } set { locked { _pauseDelay = newValue } } }
    var loseNextPauseReply: Bool { get { locked { _loseNextPauseReply } } set { locked { _loseNextPauseReply = newValue } } }

    private func request(_ line: String, _ host: String) throws {
        let down = locked { _log.append(line); return _offline.contains(host) }
        if down { throw SonosError.unreachable("test") }
    }

    private var _blocked = false
    /// Local network access refused.
    var blocked: Bool { get { locked { _blocked } } set { locked { _blocked = newValue } } }
    func search() async -> SonosSearch {
        locked {
            _log.append("discover")
            return SonosSearch(hosts: _blocked ? [] : _states.keys.sorted(), blocked: _blocked)
        }
    }
    func groups(from host: String) async throws -> [SonosGroup] {
        try request("groups \(host)", host)
        return groupList
    }
    func state(of host: String) async throws -> String {
        try request("state \(host)", host)
        return states[host] ?? "STOPPED"
    }
    func pause(_ host: String) async throws {
        try request("pause \(host)", host)
        if pauseDelay > 0 { try? await Task.sleep(for: .seconds(pauseDelay)) }
        guard groupList.contains(where: { $0.coordinator == host }) else {
            throw SonosError.rejected(status: 500, code: "800")
        }
        states[host] = "PAUSED_PLAYBACK"
        if locked({ defer { _loseNextPauseReply = false }; return _loseNextPauseReply }) {
            throw SonosError.unreachable("reply lost")
        }
    }
    func play(_ host: String) async throws {
        try request("play \(host)", host)
        guard groupList.contains(where: { $0.coordinator == host }) else {
            throw SonosError.rejected(status: 500, code: "800")
        }
        states[host] = "PLAYING"
    }
}

@Suite struct SonosPauserTests {
    private let speakers = FakeSpeakers()
    private func makePauser(room: String? = "Den", delay: Double = 0.2) -> SonosPauser {
        SonosPauser(room: { room }, speakers: speakers, resumeDelay: delay)
    }
    private func wait(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }
    private func until(_ what: String, _ condition: () -> Bool) async {
        for _ in 0..<300 where !condition() { await wait(0.01) }
        #expect(condition(), "timed out: \(what)")
    }

    @Test func offMakesNoRequests() async {
        let p = makePauser(room: nil)
        p.prepare()
        p.recordingStarted()
        await wait(0.05)
        p.recordingEnded()
        await wait(0.3)
        p.finishBeforeQuit()
        #expect(speakers.log.isEmpty)
    }

    @Test func pausesThenResumesAfterTheDelay() async {
        let p = makePauser()
        p.recordingStarted()
        await until("paused") { speakers.commands == ["pause a:1400"] }
        await wait(0.3)
        #expect(speakers.commands == ["pause a:1400"])   // stays paused while recording
        p.recordingEnded()
        await wait(0.08)
        #expect(speakers.commands == ["pause a:1400"])   // and during the delay
        await until("resumed") { speakers.commands == ["pause a:1400", "play a:1400"] }
    }

    @Test(arguments: ["STOPPED", "PAUSED_PLAYBACK"])
    func neverStartsMusicThatWasNotPlaying(state: String) async {
        speakers.states = ["a:1400": state]
        let p = makePauser(delay: 0.05)
        p.recordingStarted()
        await until("state read") { speakers.log.contains("state a:1400") }
        p.recordingEnded()
        await wait(0.3)
        #expect(speakers.commands.isEmpty)
    }

    /// Release while Pause is still on its way: Play must wait for it.
    @Test func fastReleaseNeverPlaysBeforePauseFinishes() async {
        speakers.pauseDelay = 0.3
        let p = makePauser(delay: 0)
        p.recordingStarted()
        await until("pause sent") { !speakers.commands.isEmpty }
        p.recordingEnded()
        await wait(0.1)
        #expect(speakers.commands == ["pause a:1400"])
        await until("resumed") { speakers.commands == ["pause a:1400", "play a:1400"] }
        #expect(speakers.states["a:1400"] == "PLAYING")
    }

    @Test func instantTapLeavesMusicPlaying() async {
        let p = makePauser(delay: 0)
        for _ in 0..<50 { p.recordingStarted(); p.recordingEnded() }
        await wait(0.3)
        p.finishBeforeQuit()
        #expect(speakers.states["a:1400"] == "PLAYING")
        #expect(speakers.commands.filter { $0.hasPrefix("pause") }.count
            == speakers.commands.filter { $0.hasPrefix("play") }.count)
    }

    @Test func backToBackDictationKeepsMusicPaused() async {
        let p = makePauser(delay: 0.3)
        p.recordingStarted()
        await until("paused") { speakers.commands.count == 1 }
        p.recordingEnded()
        await wait(0.1)
        p.recordingStarted()
        await wait(0.5)
        #expect(speakers.commands == ["pause a:1400"])
        p.recordingEnded()
        await until("resumed") { speakers.commands == ["pause a:1400", "play a:1400"] }
    }

    @Test func offlineSpeakerNeverBlocksTheCaller() async {
        speakers.offline = ["a:1400"]
        let p = makePauser(delay: 0.05)
        let start = Date()
        p.recordingStarted()
        p.recordingEnded()
        #expect(Date().timeIntervalSince(start) < 0.05)
        await wait(0.3)
        #expect(speakers.commands.isEmpty)
        // Back online: the next dictation works.
        speakers.offline = []
        p.recordingStarted()
        await until("paused") { speakers.commands == ["pause a:1400"] }
    }

    /// Speaker drops off during the dictation: give up, and don't start music
    /// at some later dictation.
    @Test func failedResumeIsNotOwedForever() async {
        let p = makePauser(delay: 0.05)
        p.recordingStarted()
        await until("paused") { speakers.commands.count == 1 }
        speakers.offline = ["a:1400"]
        p.recordingEnded()
        await wait(0.3)
        speakers.offline = []
        p.recordingStarted()
        await wait(0.1)
        p.recordingEnded()
        await wait(0.3)
        #expect(speakers.commands == ["pause a:1400"])
    }

    @Test func lostPauseReplyStillResumes() async {
        speakers.loseNextPauseReply = true
        let p = makePauser(delay: 0.1)
        p.recordingStarted()
        await until("paused") { speakers.commands.count == 1 }
        await wait(0.1)
        p.recordingEnded()
        await until("resumed") { speakers.commands == ["pause a:1400", "play a:1400"] }
    }

    /// The room left the group whose coordinator we knew: pause the room's
    /// new coordinator, never the old one, which is now a different room.
    @Test func changedCoordinatorBetweenDictations() async {
        speakers.groupList = [SonosGroup(coordinator: "b:1400", rooms: ["Den", "Attic"])]
        speakers.states = ["a:1400": "PLAYING", "b:1400": "PLAYING"]
        let p = makePauser(delay: 0.02)
        p.recordingStarted()
        await until("paused") { speakers.commands == ["pause b:1400"] }
        p.recordingEnded()
        await until("resumed") { speakers.commands.count == 2 }
        speakers.groupList = [SonosGroup(coordinator: "b:1400", rooms: ["Attic"]),
                              SonosGroup(coordinator: "a:1400", rooms: ["Den"])]
        p.recordingStarted()
        await until("paused again") { speakers.commands.count == 3 }
        #expect(speakers.commands.last == "pause a:1400")
    }

    @Test func coordinatorChangedDuringDictation() async {
        let p = makePauser(delay: 0.05)
        p.recordingStarted()
        await until("paused") { speakers.commands.count == 1 }
        speakers.groupList = [SonosGroup(coordinator: "b:1400", rooms: ["Den", "Attic"])]
        speakers.states = ["a:1400": "PAUSED_PLAYBACK", "b:1400": "PAUSED_PLAYBACK"]
        p.recordingEnded()
        await until("resumed on the new one") { speakers.commands.last == "play b:1400" }
    }

    @Test func alreadyResumedBySomeoneElse() async {
        let p = makePauser(delay: 0.05)
        p.recordingStarted()
        await until("paused") { speakers.commands.count == 1 }
        speakers.states = ["a:1400": "PLAYING"]
        p.recordingEnded()
        await wait(0.3)
        #expect(speakers.commands == ["pause a:1400"])
    }

    @Test func quitWhileRecordingResumesAtOnce() async {
        let p = makePauser(delay: 30)
        p.recordingStarted()
        await until("paused") { speakers.commands.count == 1 }
        p.finishBeforeQuit()
        #expect(speakers.commands == ["pause a:1400", "play a:1400"])
    }

    @Test func quitDuringTheDelayResumesAtOnce() async {
        let p = makePauser(delay: 30)
        p.recordingStarted()
        await until("paused") { speakers.commands.count == 1 }
        p.recordingEnded()
        await wait(0.05)
        p.finishBeforeQuit()
        #expect(speakers.commands == ["pause a:1400", "play a:1400"])
    }

    @Test func repeatedEndsAreHarmless() async {
        let p = makePauser(delay: 0.05)
        p.recordingEnded()
        p.recordingStarted()
        await until("paused") { speakers.commands.count == 1 }
        p.recordingEnded(); p.recordingEnded()
        await wait(0.3)
        p.recordingEnded()
        await wait(0.2)
        #expect(speakers.commands == ["pause a:1400", "play a:1400"])
    }
}

/// The real client against a small HTTP speaker on the loopback interface.
@Suite struct SonosClientTests {
    @Test func parsesGroupsWithEscapedNamesAndPairs() throws {
        let inner = """
            <ZoneGroupState><ZoneGroups>\
            <ZoneGroup Coordinator="ID_B" ID="1"><ZoneGroupMember UUID="ID_A" Location="http://192.0.2.1:1400/x.xml" ZoneName="Kid&apos;s Room"/>\
            <ZoneGroupMember UUID="ID_B" Location="http://192.0.2.2:1400/x.xml" ZoneName="Den"/></ZoneGroup>\
            <ZoneGroup Coordinator="ID_C" ID="2"><ZoneGroupMember UUID="ID_C" Location="http://192.0.2.3:1400/x.xml" ZoneName="Attic">\
            <Satellite UUID="ID_D" Location="http://192.0.2.4:1400/x.xml" ZoneName="Attic"/></ZoneGroupMember></ZoneGroup>\
            </ZoneGroups></ZoneGroupState>
            """
        let groups = try SonosClient.parseGroups(Data(SpeakerServer.groupReply(inner).utf8))
        #expect(groups == [SonosGroup(coordinator: "192.0.2.2:1400", rooms: ["Kid's Room", "Den"]),
                           SonosGroup(coordinator: "192.0.2.3:1400", rooms: ["Attic"])])
        #expect(groups[0].contains(room: "den"))
        #expect(!groups[0].contains(room: "De"))
    }

    @Test func controlsASpeakerOverHTTP() async throws {
        let server = try await SpeakerServer()
        let client = SonosClient()
        #expect(try await client.groups(from: server.host).first?.coordinator == server.host)
        #expect(try await client.state(of: server.host) == "PLAYING")
        try await client.pause(server.host)
        #expect(try await client.state(of: server.host) == "PAUSED_PLAYBACK")
        try await client.play(server.host)
        #expect(try await client.state(of: server.host) == "PLAYING")
        // Real speakers refuse a repeated Play/Pause with a SOAP fault.
        await #expect(throws: SonosError.rejected(status: 500, code: "701")) { try await client.play(server.host) }
    }

    @Test func silentSpeakerTimesOut() async throws {
        let server = try await SpeakerServer(silent: true)
        let start = Date()
        await #expect(throws: SonosError.self) {
            _ = try await SonosClient(requestTimeout: 0.3).state(of: server.host)
        }
        #expect(Date().timeIntervalSince(start) < 2)
    }
}

private final class SpeakerServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.speaker")
    private let silent: Bool
    private var playing = true
    private(set) var host = ""

    static func groupReply(_ inner: String) -> String {
        let escaped = inner.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        return envelope("<ZoneGroupState>\(escaped)</ZoneGroupState>")
    }
    private static func envelope(_ body: String) -> String {
        "<s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\"><s:Body>\(body)</s:Body></s:Envelope>"
    }

    init(silent: Bool = false) async throws {
        self.silent = silent
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.read(connection, Data())
        }
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            listener.stateUpdateHandler = { if case .ready = $0 { ready.resume() } }
            listener.start(queue: queue)
        }
        host = "127.0.0.1:\(listener.port!.rawValue)"
    }
    deinit { listener.cancel() }

    private func read(_ connection: NWConnection, _ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self, let data, error == nil else { return }
            var buffer = buffer + data
            if String(decoding: buffer, as: UTF8.self).contains("</s:Envelope>") {
                if !self.silent { self.reply(connection, String(decoding: buffer, as: UTF8.self)) }
                buffer = Data()
            }
            if !done { self.read(connection, buffer) }
        }
    }

    private func reply(_ connection: NWConnection, _ request: String) {
        var status = "200 OK", body = Self.envelope("")
        if request.contains("GetZoneGroupState") {
            body = Self.groupReply("""
                <ZoneGroupState><ZoneGroups><ZoneGroup Coordinator="ID_A"><ZoneGroupMember UUID="ID_A" \
                Location="http://\(host)/x.xml" ZoneName="Den"/></ZoneGroup></ZoneGroups></ZoneGroupState>
                """)
        } else if request.contains("GetTransportInfo") {
            body = Self.envelope("<CurrentTransportState>\(playing ? "PLAYING" : "PAUSED_PLAYBACK")</CurrentTransportState>")
        } else {
            let wantsPlay = request.contains("#Play")
            if wantsPlay == playing { status = "500 Error"; body = Self.envelope("<errorCode>701</errorCode>") }
            playing = wantsPlay
        }
        connection.send(content: Data("HTTP/1.1 \(status)\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)".utf8),
                        completion: .idempotent)
    }
}
