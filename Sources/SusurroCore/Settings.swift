import Foundation

/// One typed façade over Susurro's UserDefaults keys (review F9 / R4).
///
/// The key strings are the persisted names and must never change — existing
/// installs read them as-is, so this façade is migration-free. Inject a
/// scratch `UserDefaults(suiteName:)` in tests.
public struct Settings: @unchecked Sendable {
    /// Persisted key names. Changing any of these strands users' settings.
    public enum Key {
        public static let llmCleanupEnabled = "llmCleanupEnabled"
        public static let copyToClipboard = "copyToClipboard"
        public static let smartSpacingEnabled = "smartSpacingEnabled"
        public static let formatNumbers = "formatNumbers"
        public static let streamWhileSpeaking = "streamWhileSpeaking"
        public static let devFeedHook = "DevFeedHook"
        public static let devSonosSimOnly = "DevSonosSimOnly"
        public static let pttKeyID = "pttKeyID"
        /// Stored under the pre-rename name so upgrades keep the choice.
        public static let modeKeyID = "latchKeyID"
        /// Owned by `ModelManager` (it keeps its own accessor); listed here so
        /// the whole defaults domain is visible in one place.
        public static let activeModelID = "activeModelID"
        /// Cohere language: "en" (default when unset), another code, or "auto".
        public static let cohereLanguage = "cohereLanguage"
        /// Cohere transcript mode: "clean" (default when unset) or "verbatim".
        public static let cohereTranscriptMode = "cohereTranscriptMode"
        /// Pause Sonos (BEA-953). Unset = on only if a room is set, which is how
        /// it was turned on before it had a menu.
        public static let pauseSonos = "pauseSonosWhileDictating"
        /// Sonos room to pause (BEA-948). Kept when Pause Sonos is unticked.
        public static let pauseSonosRoom = "pauseSonosRoom"
        /// (BEA-949) Mute this Mac's output while recording. Unset = off.
        public static let muteMacWhileDictating = "muteMacWhileDictating"
    }

    public let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// LLM cleanup of transcripts. Default off.
    public var llmCleanupEnabled: Bool {
        get { defaults.bool(forKey: Key.llmCleanupEnabled) }
        nonmutating set { defaults.set(newValue, forKey: Key.llmCleanupEnabled) }
    }

    /// Also leave each dictation on the clipboard. Default off.
    public var copyToClipboard: Bool {
        get { defaults.bool(forKey: Key.copyToClipboard) }
        nonmutating set { defaults.set(newValue, forKey: Key.copyToClipboard) }
    }

    /// Smart spacing / capitalisation against the focused field. Default off.
    public var smartSpacingEnabled: Bool {
        get { defaults.bool(forKey: Key.smartSpacingEnabled) }
        nonmutating set { defaults.set(newValue, forKey: Key.smartSpacingEnabled) }
    }

    /// Format spoken numbers (times, dates, digit strings) for engines that
    /// need it (BEA-939; Cohere today). Default on.
    public var formatNumbers: Bool {
        get { defaults.object(forKey: Key.formatNumbers) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Key.formatNumbers) }
    }

    /// Experimental (BEA-941 streaming PoC): in hands-free, type agreed words
    /// while still speaking and correct them in place at the chunk end. Off by
    /// default; off = today's behaviour.
    public var streamWhileSpeaking: Bool {
        get { defaults.object(forKey: Key.streamWhileSpeaking) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Key.streamWhileSpeaking) }
    }

    /// Developer-only feed hook (no UI). Default off.
    public var devFeedHook: Bool {
        defaults.bool(forKey: Key.devFeedHook)
    }

    /// Developer-only: talk to `scripts/sonos_sim.py` and never to real speakers.
    public var devSonosSimOnly: Bool { defaults.bool(forKey: Key.devSonosSimOnly) }

    /// Saved push-to-talk key id, nil when never chosen.
    public var pttKeyID: String? {
        get { defaults.string(forKey: Key.pttKeyID) }
        nonmutating set { defaults.set(newValue, forKey: Key.pttKeyID) }
    }

    /// Cohere spoken language. Default English pinned; `.auto` detects.
    public var cohereLanguage: CohereOptions.Language {
        get { CohereOptions.Language(storageValue: defaults.string(forKey: Key.cohereLanguage)) }
        nonmutating set { defaults.set(newValue.storageValue, forKey: Key.cohereLanguage) }
    }

    /// Cohere transcript mode. Default clean.
    public var cohereTranscriptMode: CohereOptions.Mode {
        get { defaults.string(forKey: Key.cohereTranscriptMode).flatMap(CohereOptions.Mode.init(rawValue:)) ?? .clean }
        nonmutating set { defaults.set(newValue.rawValue, forKey: Key.cohereTranscriptMode) }
    }

    public var cohereOptions: CohereOptions {
        CohereOptions(language: cohereLanguage, mode: cohereTranscriptMode)
    }

    /// Pause a Sonos room while recording. Default off.
    public var pauseSonos: Bool {
        get { defaults.object(forKey: Key.pauseSonos) == nil ? pauseSonosRoom != nil : defaults.bool(forKey: Key.pauseSonos) }
        nonmutating set { defaults.set(newValue, forKey: Key.pauseSonos) }
    }

    /// The chosen Sonos room, also while Pause Sonos is off; nil when unset or blank.
    public var pauseSonosRoom: String? {
        get {
            guard let name = defaults.string(forKey: Key.pauseSonosRoom)?.trimmingCharacters(in: .whitespaces),
                  !name.isEmpty else { return nil }
            return name
        }
        nonmutating set { defaults.set(newValue, forKey: Key.pauseSonosRoom) }
    }

    /// The room to pause now: nil when Pause Sonos is off or no room is chosen.
    public var activeSonosRoom: String? { pauseSonos ? pauseSonosRoom : nil }

    /// Mute this Mac's own sound output while recording. Default off.
    public var muteMacWhileDictating: Bool {
        get { defaults.bool(forKey: Key.muteMacWhileDictating) }
        nonmutating set { defaults.set(newValue, forKey: Key.muteMacWhileDictating) }
    }

    /// Saved mode key id (cycles push-to-talk → hands-free → latch), nil when never chosen.
    public var modeKeyID: String? {
        get { defaults.string(forKey: Key.modeKeyID) }
        nonmutating set { defaults.set(newValue, forKey: Key.modeKeyID) }
    }
}

/// The code-default tuning constants in one place (review F9 / R4). Values are
/// exactly the previous literals; nothing reads them from defaults yet.
public struct Tuning: Sendable, Equatable {
    /// Hands-free pause segmentation.
    public var segmenter = PauseSegmenter.Config()
    /// Hands-free session limits (seconds).
    public var handsFreeSafetyLimit: Double = 7_200
    public var handsFreeIdleLimit: Double = 60
    public var handsFreeWarningLead: Double = 10
    /// Cap on the focused-field Accessibility read during transcription.
    public var axReadCap: Duration = .milliseconds(250)
    /// Per-element AX messaging timeout (seconds).
    public var axMessagingTimeout: Float = 0.2
    /// Model loads slower than this show the "loading model" status.
    public var slowLoadThreshold: TimeInterval = 1.5

    public init() {}

    public static let `default` = Tuning()

    public func makeHandsFreeMachine() -> HandsFreeMachine {
        HandsFreeMachine(safetyLimit: handsFreeSafetyLimit,
                         idleLimit: handsFreeIdleLimit,
                         warningLead: handsFreeWarningLead)
    }

    public func makeSegmenter() -> PauseSegmenter {
        PauseSegmenter(config: segmenter)
    }
}
