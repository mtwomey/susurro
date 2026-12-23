import Foundation
import Testing
@testable import SusurroCore

@MainActor @Suite final class WhileDictatingMenuTests {
    private let suite = "WhileDictatingMenuTests-\(UUID().uuidString)"
    private let defaults: UserDefaults
    private let settings: Settings
    private let speakers = FakeSpeakers()
    private var ready = 0

    init() {
        defaults = UserDefaults(suiteName: suite)!
        settings = Settings(defaults: defaults)
    }
    deinit { UserDefaults().removePersistentDomain(forName: suite) }

    private func makeMenu(patience: Double = 0) -> WhileDictatingMenu {
        let menu = WhileDictatingMenu(settings: settings, speakers: speakers, retryDelay: 0.01, promptPatience: patience)
        menu.onReady = { [unowned self] in ready += 1 }
        return menu
    }
    private func rooms(_ names: String...) {
        speakers.groupList = names.enumerated().map { SonosGroup(coordinator: "h\($0):1400", rooms: [$1]) }
    }
    private func wait(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }
    private func until(_ what: String, _ condition: () -> Bool) async {
        for _ in 0..<300 where !condition() { await wait(0.01) }
        #expect(condition(), "timed out: \(what)")
    }
    private func searched(_ menu: WhileDictatingMenu) async { await until("search over") { !menu.isLooking } }

    @Test func offByDefaultAndSilent() async {
        let menu = makeMenu()
        menu.opened()
        menu.lookAgain()
        menu.toggleMuteMac()
        menu.toggleMuteMac()
        let pauser = SonosPauser(room: { [settings] in settings.activeSonosRoom }, speakers: speakers)
        pauser.prepare()
        pauser.recordingStarted()
        await wait(0.1)
        pauser.recordingEnded()
        #expect(menu.view == .init(muteMac: false, pauseSonos: false))
        #expect(speakers.log.isEmpty)
    }

    @Test func muteMacIsIndependent() {
        let menu = makeMenu()
        menu.toggleMuteMac()
        #expect(settings.muteMacWhileDictating)
        #expect(menu.view == .init(muteMac: true, pauseSonos: false))
        #expect(speakers.log.isEmpty)
    }

    @Test func oneRoomIsPickedAutomatically() async {
        let menu = makeMenu()
        menu.togglePauseSonos()
        #expect(menu.view.notes == [.text("Looking for Sonos rooms\u{2026}")])
        await searched(menu)
        #expect(settings.activeSonosRoom == "Den")
        #expect(menu.view.rooms == [.init(name: "Den", isCurrent: true, isMissing: false)])
        #expect(menu.view.notes.isEmpty)
        #expect(ready == 1)
    }

    @Test func severalRoomsWaitForAChoice() async {
        rooms("Kitchen", "Den")
        let menu = makeMenu()
        menu.togglePauseSonos()
        await searched(menu)
        #expect(settings.activeSonosRoom == nil)
        #expect(menu.view.rooms.map(\.name) == ["Den", "Kitchen"])
        #expect(menu.view.rooms.allSatisfy { !$0.isCurrent })
        #expect(menu.view.notes == [.text("Choose a Sonos room")])
        menu.choose(room: "Kitchen")
        #expect(settings.activeSonosRoom == "Kitchen")
        #expect(menu.view.rooms.map(\.isCurrent) == [false, true])
        #expect(menu.view.notes.isEmpty)
    }

    @Test(arguments: [false, true])
    func noneFoundPointsAtLocalNetwork(blocked: Bool) async {
        speakers.states = [:]
        speakers.blocked = blocked
        let menu = makeMenu()
        menu.togglePauseSonos()
        await searched(menu)
        #expect(menu.view.pauseSonos)
        #expect(menu.view.rooms.isEmpty)
        #expect(menu.view.notes == [.text("No Sonos speakers found"), .localNetwork])
        // Opening the menu again tries again, without being asked.
        speakers.blocked = false
        speakers.states = ["a:1400": "PLAYING"]
        menu.opened()
        await searched(menu)
        #expect(settings.activeSonosRoom == "Den")
    }

    @Test func keepsLookingWhileThePromptIsUp() async {
        speakers.blocked = true
        let menu = makeMenu(patience: 30)
        menu.togglePauseSonos()
        await until("says so meanwhile") { menu.view.notes.contains(.localNetwork) }
        #expect(menu.isLooking)
        speakers.blocked = false   // the user clicked Allow
        await searched(menu)
        #expect(settings.activeSonosRoom == "Den")
    }

    @Test func missingRoomIsNamedAndKept() async {
        settings.pauseSonosRoom = "Office"
        let menu = makeMenu()
        menu.opened()
        await searched(menu)
        #expect(menu.view.notes == [.text("Office not found")])
        #expect(menu.view.rooms == [.init(name: "Office", isCurrent: true, isMissing: true),
                                    .init(name: "Den", isCurrent: false, isMissing: false)])
        #expect(settings.pauseSonosRoom == "Office")
    }

    /// Set up with the Terminal commands of the test versions.
    @Test func hiddenSettingsCarryOver() async {
        defaults.set("den", forKey: "pauseSonosRoom")
        defaults.set(true, forKey: "muteMacWhileDictating")
        let menu = makeMenu()
        #expect(menu.view == .init(muteMac: true, pauseSonos: true,
                                   rooms: [.init(name: "den", isCurrent: true, isMissing: false)]))
        #expect(speakers.log.isEmpty)
        #expect(settings.activeSonosRoom == "den")
        menu.opened()
        await searched(menu)
        #expect(menu.view.rooms == [.init(name: "Den", isCurrent: true, isMissing: false)])
        #expect(menu.view.notes.isEmpty)
    }

    @Test func untickingRemembersTheRoom() async {
        rooms("Den", "Kitchen")
        settings.pauseSonosRoom = "Kitchen"
        let menu = makeMenu()
        menu.togglePauseSonos()
        #expect(settings.activeSonosRoom == nil)
        #expect(settings.pauseSonosRoom == "Kitchen")
        #expect(menu.view == .init(muteMac: false, pauseSonos: false))
        menu.opened()
        await wait(0.05)
        #expect(speakers.log.isEmpty)
        menu.togglePauseSonos()
        await searched(menu)
        #expect(settings.activeSonosRoom == "Kitchen")
    }

    @Test func untickingStopsTheSearch() async {
        speakers.blocked = true
        let menu = makeMenu(patience: 30)
        menu.togglePauseSonos()
        await until("started") { !speakers.log.isEmpty }
        menu.togglePauseSonos()
        await wait(0.05)
        let before = speakers.log.count
        await wait(0.1)
        #expect(speakers.log.count == before)
        #expect(menu.view.notes.isEmpty)
    }

    @Test func reopeningSoonDoesNotSearchAgain() async {
        settings.pauseSonosRoom = "Den"
        let menu = makeMenu()
        menu.opened()
        await searched(menu)
        let before = speakers.log.count
        menu.opened()
        await wait(0.05)
        #expect(speakers.log.count == before)
        menu.lookAgain()
        await searched(menu)
        #expect(speakers.log.count > before)
    }

    @Test func untickingMidDictationStillRestores() async {
        settings.pauseSonosRoom = "Den"
        settings.muteMacWhileDictating = true
        let output = FakeOutput()
        let menu = makeMenu()
        let both: [QuietWhileRecording] = [
            MacMuter(isOn: { [settings] in settings.muteMacWhileDictating }, output: output, defaults: defaults,
                     resumeDelay: 0.05, recheckInterval: 0.02),
            SonosPauser(room: { [settings] in settings.activeSonosRoom }, speakers: speakers, resumeDelay: 0.05),
        ]
        both.forEach { $0.recordingStarted() }
        await until("quiet") { output.log.count == 1 && speakers.states["a:1400"] == "PAUSED_PLAYBACK" }
        menu.toggleMuteMac()
        menu.togglePauseSonos()
        both.forEach { $0.recordingEnded() }
        await until("restored") { output.log.count == 2 && speakers.commands == ["pause a:1400", "play a:1400"] }
        // And off means off from the next dictation.
        both.forEach { $0.recordingStarted() }
        await wait(0.05)
        both.forEach { $0.recordingEnded() }
        #expect(output.log.count == 2 && speakers.commands.count == 2)
    }

    /// Another room picked before the first one resumed: neither stays paused.
    @Test func switchingRoomsResumesTheOldOne() async {
        speakers.groupList = [SonosGroup(coordinator: "a:1400", rooms: ["Den"]),
                              SonosGroup(coordinator: "b:1400", rooms: ["Kitchen"])]
        speakers.states = ["a:1400": "PLAYING", "b:1400": "PLAYING"]
        settings.pauseSonosRoom = "Den"
        let pauser = SonosPauser(room: { [settings] in settings.activeSonosRoom }, speakers: speakers, resumeDelay: 0.2)
        pauser.recordingStarted()
        await until("first paused") { speakers.states["a:1400"] == "PAUSED_PLAYBACK" }
        pauser.recordingEnded()
        settings.pauseSonosRoom = "Kitchen"
        pauser.recordingStarted()
        await until("switched") { speakers.commands == ["pause a:1400", "play a:1400", "pause b:1400"] }
        pauser.recordingEnded()
        await until("both playing") { speakers.states.values.allSatisfy { $0 == "PLAYING" } }
    }
}
