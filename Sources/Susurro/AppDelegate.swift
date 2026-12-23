import AppKit
import AVFoundation
import Carbon.HIToolbox
import SusurroCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    // Production capture: AVAudioEngine. Alternatives (raw CoreAudio HAL, ScreenCaptureKit)
    // were evaluated and rejected — see docs/history/PLAN.md ("mic-mode pill"); their
    // recorders were deleted in R0 and live on in git history.
    private let recorder = AudioRecorder()
    private let overlay = OverlayController()
    private let postProcessor = PostProcessor()
    private let models = ModelManager()
    private let toast = ToastPanel()
    private let helpWindow = HelpWindowController()

    private var cleaner: (any TextCleaning)?
    /// Typed façade over the UserDefaults keys; tuning constants (F9, R4).
    private let settings = Settings()
    private let tuning = Tuning.default
    private let sonos = SonosClient(simulatedOnly: Settings().devSonosSimOnly)
    /// The "While Dictating" menu, each on its own: mute this Mac (BEA-949) and
    /// pause a Sonos room (BEA-948). The Mac first, so that at quit a slow
    /// speaker can't hold up the unmute.
    private lazy var quieters: [QuietWhileRecording] = [
        MacMuter(isOn: { Settings().muteMacWhileDictating }, output: SystemOutputDevices()),
        SonosPauser(room: { Settings().activeSonosRoom }, speakers: sonos),
    ]
    // Self-tracking, not an Accessibility read — see docs/history/SMART_SPACING_PLAN.md.
    private let hotkey = HotkeyMonitor()

    // Hands-free (BEA-651). The machine decides; the rest is plumbing.
    private lazy var handsFree = tuning.makeHandsFreeMachine()
    private lazy var hfSession = HandsFreeSession(tuning: tuning)  // audio → chunks
    private var hfTimer: Timer?
    private var hfPID: pid_t?
    private var hfBundleID: String?
    private var hfAppObserver: NSObjectProtocol?
    /// Latch (BEA-691): the pinned target, nil unless latched.
    private var hfLatch: LatchSession?
    /// The current latch request; any bump makes an in-flight pin stale.
    private var latchToken = LatchToken.next()
    /// One FIFO for every insertion, push-to-talk and hands-free (BEA-665, R3).
    private let insertionQueue = InsertionQueue()
    /// Keystrokes, clipboard/secure-input/app-switch policy and the
    /// self-tracked DictationMemory (BEA-665, R3).
    private let executor = InsertExecutor(inserter: KeystrokeInserter(), frontmost: SystemFrontmostApp(),
                                          clipboard: GeneralPasteboard())
    private var now: Double { ProcessInfo.processInfo.systemUptime }
    private lazy var engines: EngineController = {
        let c = EngineController(models: models, toast: toast, tuning: tuning)
        c.onStateChange = { [unowned self] in self.statusMenu.updateStatusIcon() }
        c.setStatus = { [unowned self] in self.statusMenu.setStatus($0) }
        c.clearStatus = { [unowned self] in self.statusMenu.clearStatus() }
        c.rebuildModelMenu = { [unowned self] in self.statusMenu.rebuildModelMenu() }
        c.hotkeyTitle = { [unowned self] in self.hotkey.key.title }
        return c
    }()
    private var engine: (any TranscriptionEngine)? { engines.engine }
    /// Transcribe-and-insert for every dictation, with the hands-free and
    /// cross-dictation join state (review F1/R4).
    private lazy var dictation = DictationController(
        engine: { [unowned self] in self.engines.slot.lease() }, cleaner: { [unowned self] in self.cleaner },
        postProcessor: postProcessor, settings: settings, executor: executor, toast: toast)
    private lazy var statusMenu: StatusMenuController = {
        let m = StatusMenuController(models: models, toast: toast, hotkey: hotkey,
                                     engines: { [unowned self] in self.engines }, postProcessor: postProcessor,
                                     helpWindow: helpWindow, settings: settings,
                                     whileDictating: WhileDictatingMenu(settings: settings, speakers: sonos))
        m.whileDictating.onReady = { [unowned self] in self.quieters.forEach { $0.prepare() } }
        m.cleaner = { [unowned self] in self.cleaner }
        m.onSmartSpacingOff = { [unowned self] in self.executor.memory.clear() }
        return m
    }()
    private var axPollTimer: Timer?
    private lazy var devHooks = DevHooks(
        feed: { [unowned self] samples, pid, bundleID in
            self.insertionQueue.enqueue { [weak self] in
                await self?.dictation.transcribeAndInsert(samples, releasePID: pid, releaseBundleID: bundleID,
                                                expectedPID: nil, trigger: .devFeed)?.value
            }
        },
        probeInputs: { [unowned self] pid in
            .init(memory: self.executor.memory.insertionIfStillFocused(pid: pid), engine: self.engine?.kind,
                  smartSpacing: self.settings.smartSpacingEnabled, autoCapitalize: self.postProcessor.autoCapitalizeEnabled)
        })


    func applicationDidFinishLaunching(_ notification: Notification) {
        devHooks.handsFreeFeed = { [unowned self] samples in self.devHandsFreeFeed(samples) }
        devHooks.install()
        if #available(macOS 26.0, *) {
            let cleaner = TranscriptCleaner()
            self.cleaner = cleaner
            if settings.llmCleanupEnabled {
                Task.detached { cleaner.prewarm() }
            }
        }
        statusMenu.build()

        setUpHotkey()

        // Request mic permission up front, decoupled from the first recording,
        // so the permission dialog can't interrupt an in-flight engine start.
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            Log.dictation.event("mic permission granted=\(granted)")
            if !granted {
                Task { @MainActor [weak self] in
                    self?.statusMenu.micDenied()
                }
            }
        }

        // Feed recorder levels to the overlay waveform (audio thread → main hop)
        recorder.levelHandler = { level in
            DispatchQueue.main.async { [weak self] in
                self?.overlay.push(level: level)
            }
        }

        // Mic unplugged / input device switched mid-recording: discard cleanly
        recorder.onInterruption = {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.recorder.isRecording else { return }
                if self.hfTimer != nil {
                    // Hands-free: keep what was heard before the change.
                    self.handsFree.reset()
                    self.hfEnd(insert: true, reason: nil)
                    self.toast.show("Hands-free stopped — microphone changed")
                    Log.handsfree.event("interrupted by audio configuration change")
                    return
                }
                self.handsFree.reset()
                _ = self.recorder.stop()
                self.quieters.forEach { $0.recordingEnded() }
                self.overlay.hide()
                self.toast.show("Recording interrupted — microphone changed")
                Log.dictation.event("recording interrupted by audio configuration change")
            }
        }

        engines.load()
        quieters.forEach { $0.prepare() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        quieters.forEach { $0.finishBeforeQuit() }
    }

    // MARK: - Hotkey (push-to-talk)

    private func setUpHotkey() {
        hotkey.onPress = { [weak self] in guard let self else { return }; _ = self.hfEvent(.pttDown(at: self.now)) }
        hotkey.onRelease = { [weak self] in guard let self else { return }; _ = self.hfEvent(.pttUp(at: self.now)) }
        hotkey.onModeTap = { [weak self] in guard let self else { return }; _ = self.hfEvent(.modeTap(at: self.now)) }
        // Latch overlay click (BEA-691): Stop inserts what is left, Discard drops it.
        overlay.onStop = { [weak self] in
            guard let self, self.hfTimer != nil else { return }
            self.handsFree.reset()
            self.hfEnd(insert: true, reason: .tapped)
        }
        overlay.onDiscard = { [weak self] in
            guard let self, self.hfTimer != nil else { return }
            self.handsFree.reset()
            self.hfEnd(insert: false, reason: nil)
        }
        dictation.onLatchFailure = { [weak self] report, pin in
            self?.hfLatchFailed(report, pin: pin)
        }
        hotkey.onEscape = { [weak self] in guard let self else { return false }; return self.hfEvent(.escape(at: self.now)) }

        if HotkeyMonitor.ensureAccessibility(prompt: true), hotkey.start() {
            hotkeyGranted()
        } else {
            Log.dictation.event("accessibility not granted yet — polling")
            statusMenu.setHotkeyStatus("grant Accessibility in System Settings")
            axPollTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if HotkeyMonitor.ensureAccessibility(prompt: false), self.hotkey.start() {
                        self.axPollTimer?.invalidate()
                        self.axPollTimer = nil
                        self.hotkeyGranted()
                    }
                }
            }
        }
    }

    private func hotkeyGranted() {
        Log.dictation.event("event tap active")
        statusMenu.setHotkeyStatus("hold \(hotkey.key.title) to dictate")
    }

    private func pttPressed() {
        guard !recorder.isRecording else { return }
        guard engine != nil else {
            // Never ignore the key silently: say why nothing is happening.
            if let why = engines.unavailableMessage { toast.show(why) }
            return
        }
        // Before the microphone opens (which takes a while), so the sound stops sooner.
        quieters.forEach { $0.recordingStarted() }
        do {
            try recorder.start()
            Log.dictation.event("recording")
            overlay.show()
        } catch {
            quieters.forEach { $0.recordingEnded() }
            Log.dictation.failure("recorder.start failed: \(error)")
            toast.show("Couldn't start the microphone (\(error)) — check the input device in Sound settings")
        }
    }

    private func pttReleased() {
        quieters.forEach { $0.recordingEnded() }
        guard recorder.isRecording else { return }
        let samples = recorder.stop()
        overlay.hide()
        Log.dictation.event("stopped (\(samples.count) samples), transcribing")
        let releaseApp = NSWorkspace.shared.frontmostApplication
        let pid = releaseApp?.processIdentifier, bundleID = releaseApp?.bundleIdentifier
        // Queued behind any earlier dictation (PTT or a hands-free tail), so
        // quick releases type in order (BEA-665, F3).
        insertionQueue.enqueue { [weak self] in
            await self?.dictation.transcribeAndInsert(samples, releasePID: pid, releaseBundleID: bundleID,
                                            expectedPID: nil)?.value
        }
    }

    // MARK: - Hands-free (BEA-651)

    /// Feed the hands-free machine and carry out its effects. Returns whether
    /// the key event should be swallowed (only Esc while latched).
    private func hfEvent(_ event: HandsFreeMachine.Event) -> Bool {
        let out = handsFree.handle(event)
        for effect in out.effects { hfApply(effect) }
        return out.swallow
    }

    private func hfApply(_ effect: HandsFreeMachine.Effect) {
        switch effect {
        case .startRecording:
            pttPressed()
            if !recorder.isRecording { handsFree.reset() } // model not ready, mic failed
        case .handsFree:
            hfBegin()
        case .requestLatch:
            hfRequestLatch()
        case .pushToTalk:
            hfDropLatch()
        case .stopAndInsert(let reason):
            if hfTimer != nil { hfEnd(insert: true, reason: reason) } else { pttReleased() }
        case .cancel:
            hfEnd(insert: false, reason: nil)
        case .warnAutoStop(let reason, let remaining):
            overlay.setWarning(true)
            let secs = Int(remaining.rounded())
            toast.show(reason == .idle
                ? "No speech — hands-free stops in \(secs) s"
                : "Hands-free reaches its 2-hour limit in \(secs) s")
        }
    }

    private func hfBegin() {
        guard recorder.isRecording else { handsFree.reset(); return }
        hfStartSession()
    }

    /// Dev hook (BEA-941): run a hands-free session fed from a WAV at
    /// real-time pace instead of the microphone; ends when the clip is done.
    private var hfSourceOverride: WavPlaybackSource?
    func devHandsFreeFeed(_ samples: [Float]) {
        guard hfTimer == nil, !recorder.isRecording else {
            Log.handsfree.event("dev hands-free feed refused - a session is running"); return
        }
        hfSourceOverride = WavPlaybackSource(samples: samples + [Float](repeating: 0, count: 32_000))
        Log.handsfree.event("dev hands-free feed (\(samples.count) samples)")
        quieters.forEach { $0.recordingStarted() }
        hfStartSession()
    }
    private var hfSource: AudioSource { hfSourceOverride ?? recorder }

    private func hfStartSession() {
        let app = NSWorkspace.shared.frontmostApplication
        hfPID = app?.processIdentifier
        hfBundleID = app?.bundleIdentifier
        hfSession = HandsFreeSession(tuning: tuning)
        dictation.joiner = HeldMarkJoiner()
        dictation.prevChunk = nil
        overlay.setHandsFree(true)
        Log.handsfree.event("latched")
        hfTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            Task { @MainActor [weak self] in self?.hfPump() }
        }
        hfAppObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated { [weak self] in
                guard let self, self.hfTimer != nil, pid != self.hfPID,
                      pid != ProcessInfo.processInfo.processIdentifier else { return }
                _ = self.hfEvent(.appSwitched(at: self.now))
            }
        }
    }

    /// Latch v1 (BEA-691): engage only on allowlisted targets. Until a bridge
    /// pins the target, refuse with a pill and carry on in hands-free.
    private func hfRequestLatch() {
        let app = NSWorkspace.shared.frontmostApplication
        let name = app?.localizedName ?? "this app"
        // Full support or nothing: allowlisted app whose bridge pins now.
        // Pin off the main thread (docs/BRIDGES.md defect 1): the tap
        // callback returns at once; the bridge talks to the app on a GCD
        // queue; the result is applied only if this request is still current.
        latchToken = LatchToken.next()
        let token = latchToken
        guard hfTimer != nil, let app, app.processIdentifier == hfPID, let bundleID = app.bundleIdentifier else {
            toast.show(LatchDelivery.notSupportedPill(appName: name))
            Log.handsfree.event("latch refused (no hands-free target)")
            _ = hfEvent(.latchRefused)
            return
        }
        let version = app.bundleURL.flatMap { Bundle(url: $0)?.infoDictionary?["CFBundleShortVersionString"] as? String }
        let request = LatchPinRequest(pid: app.processIdentifier, bundleID: bundleID, appName: name, token: token,
                                      appVersion: LatchAllowlist.parseVersion(version))
        let icon = app.icon
        DispatchQueue.global(qos: .userInitiated).async {
            let result = LatchPolicy.engage(request)
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.hfLatchEngaged(result, token: token, icon: icon, appName: name) }
            }
        }
    }

    private func hfLatchEngaged(_ result: Result<any LatchTarget, LatchRefusal>, token: Int,
                                icon: NSImage?, appName: String) {
        let current = token == latchToken && hfTimer != nil && handsFree.isLatched
            && NSWorkspace.shared.frontmostApplication?.processIdentifier == hfPID
        switch result {
        case .success(let target) where current:
            let session = LatchSession(target: target)
            hfLatch = session
            overlay.setLatch(icon: icon, app: target.pin.appName, document: target.pin.documentName)
            toast.show("Latched to \(target.pin.appName) — \(target.pin.documentName)")
            Log.handsfree.event("latched method=\(target.pin.method.rawValue)")
        case .success(let target):
            // Stale: the user moved on while the app answered. Let go.
            Task { await LatchSession(target: target).release() }
            Log.handsfree.event("latch pin arrived stale; released")
        case .failure(let refusal):
            guard token == latchToken, handsFree.isLatched else { return }
            toast.show(refusal.pill(appName: appName))
            Log.handsfree.event("latch refused \(refusal)")
            _ = hfEvent(.latchRefused)
        }
    }

    /// Latch failed: keep every undelivered word (the clipboard holds all of
    /// them, appended), say why once, carry on in hands-free. Never retried
    /// anywhere else.
    private func hfLatchFailed(_ report: LatchSession.Report, pin: LatchPin) {
        if let text = report.clipboardText {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        guard report.endedNow, case .failed(let failure) = report.outcome else { return }
        toast.show(LatchDelivery.pillText(failure, pin: pin))
        Log.handsfree.event("latch ended failure=\(failure)")
        releaseLatch()
        _ = hfEvent(.latchEnded)
    }

    /// Release off the main thread, ordered after any in-flight insert.
    private func releaseLatch() {
        if let session = hfLatch { Task { await session.release() } }
        hfLatch = nil
        overlay.clearLatch()
    }

    /// Back to push-to-talk while held: release any latch pin.
    private func hfDropLatch() {
        latchToken = LatchToken.next()   // a pin still in flight becomes stale
        releaseLatch()
        Log.handsfree.event("push-to-talk")
    }
    /// Drain new audio, cut at pauses, queue finished chunks, drive auto-stop.
    private func hfPump() {
        guard hfTimer != nil else { return }
        let pump = hfSession.pump(hfSource)
        pump.chunks.forEach(hfDispatch)
        hfMaybeStreamPreview()
        if let src = hfSourceOverride, src.isExhausted {
            hfEnd(insert: true, reason: nil)
            return
        }
        if pump.heardSpeech {
            overlay.setWarning(false)
            _ = hfEvent(.heardSpeech(at: now))
        }
        _ = hfEvent(.tick(at: now))
    }

    /// Streaming PoC (BEA-941): every HandsFreeStreaming.previewStep s of the chunk being spoken, queue
    /// one preview — only when nothing else is queued, never latched.
    private var hfLastPreviewSamples = 0
    private func hfMaybeStreamPreview() {
        guard settings.streamWhileSpeaking, hfLatch == nil, insertionQueue.pending == 0,
              let pid = hfPID, let partial = hfSession.partial else {
            if hfSession.partial == nil { hfLastPreviewSamples = 0 }
            return
        }
        let n = partial.samples.count
        let step = HandsFreeStreaming.previewStepSamples
        guard n >= step, n - hfLastPreviewSamples >= step || n < hfLastPreviewSamples else { return }
        hfLastPreviewSamples = n
        let generation = dictation.gate.token, bundleID = hfBundleID
        insertionQueue.enqueue(isCurrent: { [weak self] in self?.dictation.gate.isCurrent(generation) ?? false }) {
            [weak self] in
            await self?.dictation.streamPreview(partial, pid: pid, bundleID: bundleID, hfToken: generation)
        }
    }

    private func hfDispatch(_ info: HFChunk) {
        hfLastPreviewSamples = 0
        let chunk = info.samples
        Log.handsfree.event("chunk \(chunk.count) samples")
        let generation = dictation.gate.token
        let pid = hfPID, bundleID = hfBundleID, latch = hfLatch
        // Chunks are transcribed and typed strictly in order, in the same
        // queue as push-to-talk (BEA-665).
        insertionQueue.enqueue(isCurrent: { [weak self] in self?.dictation.gate.isCurrent(generation) ?? false }) {
            [weak self] in
            await self?.dictation.transcribeAndInsert(chunk, releasePID: pid, releaseBundleID: bundleID,
                                            expectedPID: pid, hfChunk: info, hfToken: generation,
                                            latch: latch)?.value
        }
    }

    private func hfEnd(insert: Bool, reason: HandsFreeMachine.StopReason?) {
        quieters.forEach { $0.recordingEnded() }
        hfTimer?.invalidate()
        hfTimer = nil
        hfLastPreviewSamples = 0
        if let hfAppObserver { NSWorkspace.shared.notificationCenter.removeObserver(hfAppObserver) }
        hfAppObserver = nil
        if insert {
            let chunks = hfSession.finish(hfSource)
            overlay.hide()
            chunks.forEach(hfDispatch)
            // After the last chunk is typed, type its held end mark (BEA-657),
            // only if the same app is still frontmost.
            let generation = dictation.gate.token
            let pid = hfPID, latch = hfLatch
            insertionQueue.enqueue(isCurrent: { [weak self] in self?.dictation.gate.isCurrent(generation) ?? false }) {
                [weak self] in
                guard let self else { return }
                if let latch {
                    // Latched: the end mark goes to the pin, never the frontmost app.
                    await self.dictation.finishLatched(latch)
                    await latch.release()
                    return
                }
                self.dictation.prevChunk = nil
                self.executor.typeHeldMark(self.dictation.joiner.stop(), sessionPID: pid)
            }
            hfLatch = nil
        } else {
            hfSession.discard(hfSource)
            overlay.hide()
            dictation.gate.cancel() // drop chunks not yet typed, incl. one mid-transcription
            dictation.joiner.discard() // and the held mark with them
            dictation.prevChunk = nil
            dictation.resetStream()
            latchToken = LatchToken.next()
            releaseLatch()
        }
        if hfSourceOverride != nil { hfSourceOverride = nil; overlay.hide(); handsFree.reset() }
        Log.handsfree.event("ended insert=\(insert) reason=\(String(describing: reason)) samples=\(hfSession.total)")
        switch reason {
        case .idle?: toast.show("Hands-free stopped — no speech for 60 s")
        case .safetyLimit?: toast.show("Hands-free stopped — 2-hour limit")
        case .appSwitched?: toast.show("Hands-free stopped — you switched apps")
        case nil where !insert: toast.show("Hands-free discarded")
        default: break
        }
    }

    // Menu bar icon stays static: the overlay waveform (and the system mic pill)
    // are the recording indicators — a third one was visual noise.

}

/// One hands-free chunk's audio plus where its speech starts/ends (relative
/// sample indices), kept so the next chunk can build a joint clip (BEA-657).
typealias HFChunk = DictationPipeline.ChunkAudio

/// Dev hook source (BEA-941): hands out a WAV's samples at real-time pace.
@MainActor
final class WavPlaybackSource: AudioSource {
    private let samples: [Float]
    private var offset = 0
    private let start = Date()
    init(samples: [Float]) { self.samples = samples }
    var isExhausted: Bool { offset >= samples.count }
    nonisolated func takeAvailable() -> [Float] { MainActor.assumeIsolated { take() } }
    nonisolated func stop() -> [Float] {
        MainActor.assumeIsolated {
            defer { offset = samples.count }
            return Array(samples[min(offset, samples.count)...])
        }
    }
    private func take() -> [Float] {
        let due = min(samples.count, Int(Date().timeIntervalSince(start) * 16_000))
        guard due > offset else { return [] }
        defer { offset = due }
        return Array(samples[offset..<due])
    }
}
