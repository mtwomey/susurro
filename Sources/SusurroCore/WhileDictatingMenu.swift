import Foundation

/// What the "While Dictating" submenu shows and does (BEA-953), without
/// AppKit: `StatusMenuController` only draws `view` and forwards clicks.
///
/// Speakers are searched for only while Pause Sonos is ticked, and only when
/// the user ticks it, asks to look again or opens the submenu. Searches run in
/// the background; `onChange` says when there is something new to draw.
@MainActor
public final class WhileDictatingMenu {
    public struct Room: Equatable, Sendable {
        public var name: String
        public var isCurrent: Bool
        /// The chosen room, but the last search did not find it.
        public var isMissing: Bool
    }
    public enum Note: Equatable, Sendable {
        case text(String)
        /// Opens the Local Network settings.
        case localNetwork
    }
    public struct View: Equatable, Sendable {
        public var muteMac: Bool
        public var pauseSonos: Bool
        /// Empty while Pause Sonos is off.
        public var rooms: [Room] = []
        /// Grey lines below the checkboxes.
        public var notes: [Note] = []
    }

    public var onChange: () -> Void = {}
    /// A setting was turned on and is usable: get ready for the next dictation.
    public var onReady: () -> Void = {}

    private let settings: Settings
    private let speakers: any SonosSpeakers
    private let retryDelay: TimeInterval
    /// How long to wait for the answer to the macOS local network prompt.
    private let promptPatience: TimeInterval
    /// Reopening the submenu within this time shows the rooms already found.
    private let freshFor: TimeInterval

    /// Rooms from the last search, nil before the first one ends.
    private var found: [String]?
    private var foundAt = 0.0
    private var showLooking = false
    private var search: Task<Void, Never>?

    public init(settings: Settings, speakers: any SonosSpeakers, retryDelay: TimeInterval = 2,
                promptPatience: TimeInterval = 60, freshFor: TimeInterval = 30) {
        self.settings = settings
        self.speakers = speakers
        self.retryDelay = retryDelay
        self.promptPatience = promptPatience
        self.freshFor = freshFor
    }

    public var isLooking: Bool { search != nil }

    public var view: View {
        var view = View(muteMac: settings.muteMacWhileDictating, pauseSonos: settings.pauseSonos)
        guard view.pauseSonos else { return view }
        let room = settings.pauseSonosRoom
        let names = found ?? []
        view.rooms = names.map { Room(name: $0, isCurrent: Self.same($0, room), isMissing: false) }
        let missing = room != nil && !view.rooms.contains { $0.isCurrent }
        if let room, missing {
            view.rooms.insert(Room(name: room, isCurrent: true, isMissing: found != nil), at: 0)
        }
        if found == nil {
            if showLooking { view.notes = [.text("Looking for Sonos rooms\u{2026}")] }
        } else if names.isEmpty {
            // No access and no speakers can look the same, so cover both.
            view.notes = [.text(room.map { "\($0) not found" } ?? "No Sonos speakers found"), .localNetwork]
        } else if let room, missing {
            view.notes = [.text("\(room) not found")]
        } else if room == nil {
            view.notes = [.text("Choose a Sonos room")]
        }
        return view
    }

    // MARK: - Actions

    public func toggleMuteMac() {
        settings.muteMacWhileDictating.toggle()
        if settings.muteMacWhileDictating { onReady() }
        onChange()
    }

    public func togglePauseSonos() {
        settings.pauseSonos.toggle()
        if settings.pauseSonos {
            look(asked: true)
        } else {
            search?.cancel()
            search = nil
            found = nil
        }
        onChange()
    }

    public func choose(room: String) {
        settings.pauseSonosRoom = room
        onReady()
        onChange()
    }

    public func lookAgain() {
        guard settings.pauseSonos else { return }
        look(asked: true)
        onChange()
    }

    /// The submenu is opening. Returns at once.
    public func opened() {
        guard settings.pauseSonos, search == nil else { return }
        if let found, !found.isEmpty, Self.now() - foundAt < freshFor { return }
        look(asked: false)
    }

    // MARK: - Searching

    private static func now() -> Double { ProcessInfo.processInfo.systemUptime }
    private static func same(_ a: String, _ b: String?) -> Bool {
        b.map { a.compare($0, options: .caseInsensitive) == .orderedSame } ?? false
    }

    private func look(asked: Bool) {
        search?.cancel()
        if asked { found = nil }
        showLooking = asked || settings.pauseSonosRoom == nil
        let deadline = Self.now() + (asked ? promptPatience : 0)
        search = Task { [weak self, speakers, retryDelay] in
            var tries = 0
            while true {
                tries += 1
                let answer = await speakers.search()
                if Task.isCancelled { return }
                let rooms = await Self.rooms(from: answer.hosts, speakers)
                // Cancelled also means unticked or replaced by a newer search.
                guard !Task.isCancelled, let self else { return }
                // The first answers can be slow, and the user may still be
                // reading the macOS prompt.
                let again = rooms.isEmpty && (answer.blocked ? Self.now() < deadline : tries < 3)
                if !again { self.search = nil }
                if !again || answer.blocked { self.finish(rooms, asked: asked) }
                if !again { return }
                try? await Task.sleep(for: .seconds(retryDelay))
                if Task.isCancelled { return }
            }
        }
    }

    private func finish(_ rooms: [String], asked: Bool) {
        guard settings.pauseSonos else { return }
        found = rooms
        foundAt = Self.now()
        let picked = settings.pauseSonosRoom == nil && rooms.count == 1
        if picked { settings.pauseSonosRoom = rooms[0] }
        if picked || asked, rooms.contains(where: { Self.same($0, settings.pauseSonosRoom) }) { onReady() }
        onChange()
    }

    /// Every room any speaker knows about, sorted.
    private nonisolated static func rooms(from hosts: [String], _ speakers: any SonosSpeakers) async -> [String] {
        await withTaskGroup(of: Set<String>.self) { tasks in
            for host in hosts {
                tasks.addTask {
                    let groups = (try? await speakers.groups(from: host)) ?? []
                    return groups.reduce(into: []) { $0.formUnion($1.rooms) }
                }
            }
            return await tasks.reduce(into: Set<String>()) { $0.formUnion($1) }
        }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}
