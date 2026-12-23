import Foundation

/// When to make something quiet while Susurro records, and when to put it
/// back. Subclasses do the how: `SonosPauser` (a Sonos room) and `MacMuter`
/// (this Mac's own output). Each has its own setting and its own worker, so
/// one can never delay the other.
///
/// `recordingStarted`/`recordingEnded` only note what is wanted and return.
/// A single worker task compares that with what was done and runs one step at
/// a time, so an undo can never overtake its do. Failures are only logged.
public class QuietWhileRecording: @unchecked Sendable {
    private let resumeDelay: TimeInterval

    // Guarded by `lock`, also in subclasses.
    private let lock = NSLock()
    private(set) var recording = false
    private var checkedThisRecording = false
    private(set) var pressedAt = 0.0
    private var resumeAt = 0.0
    var working = false
    private var choresWanted = false
    private var sleeper: Task<Void, Never>?
    private var idleWaiters: [DispatchSemaphore] = []

    init(resumeDelay: TimeInterval) { self.resumeDelay = resumeDelay }

    static func now() -> Double { ProcessInfo.processInfo.systemUptime }
    func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    // MARK: - For subclasses

    /// `lock` held. Whether the setting is on; false skips this recording.
    func willStart() -> Bool { false }
    /// `lock` held.
    func didEnd(held: TimeInterval) {}
    /// `lock` held. Whether there is something to put back.
    var owes: Bool { false }
    /// `lock` held. Seconds between `recheck()` calls while recording, nil for none.
    var recheckInterval: TimeInterval? { nil }

    // On the worker, one at a time.
    func engage() async {}
    func recheck() async {}
    /// Must leave `owes` false, unless a new recording got in first.
    func release() async {}
    /// Work asked for with `requestChores()`.
    func chores() async {}

    // MARK: - Events (any thread, never block)

    /// Once at launch.
    public func prepare() {}

    public func recordingStarted() {
        locked {
            guard willStart() else { return }
            recording = true
            checkedThisRecording = false
            pressedAt = Self.now()
            kick()
        }
    }

    /// Safe to call more than once, and when nothing was started.
    public func recordingEnded() {
        locked {
            guard recording else { return }
            recording = false
            resumeAt = Self.now() + resumeDelay
            didEnd(held: Self.now() - pressedAt)
            kick()
        }
    }

    /// App is quitting: put things back now if we owe it. Blocks at most
    /// `timeout`, and not at all when there is nothing to finish.
    public func finishBeforeQuit(timeout: TimeInterval = 2) {
        let done = DispatchSemaphore(value: 0)
        let wait: Bool = locked {
            recording = false
            resumeAt = 0
            // Working without a debt is a lookup or a step not yet taken,
            // which is dropped once `recording` is false.
            guard working || owes else { return false }
            idleWaiters.append(done)
            kick()
            return true
        }
        if wait, done.wait(timeout: .now() + timeout) == .timedOut { quitTimedOut() }
    }
    func quitTimedOut() {}

    func requestChores() {
        locked { choresWanted = true; kick() }
    }

    // MARK: - Worker

    /// Call with `lock` held.
    private func kick() {
        sleeper?.cancel()
        guard !working else { return }
        working = true
        Task.detached(priority: .userInitiated) { [self] in await work() }
    }

    private enum Step { case chores, engage, sleep(Task<Void, Never>), watch(Task<Void, Never>), release, idle }

    private func nap(_ seconds: TimeInterval) -> Task<Void, Never> {
        let nap = Task { () -> Void in try? await Task.sleep(for: .seconds(seconds)) }
        sleeper = nap
        return nap
    }

    private func nextStep() -> Step {
        locked {
            sleeper = nil
            if choresWanted {
                choresWanted = false
                return .chores
            }
            if recording, !checkedThisRecording {
                checkedThisRecording = true
                return .engage
            }
            if recording, let recheckInterval { return .watch(nap(recheckInterval)) }
            if !recording, owes {
                let left = resumeAt - Self.now()
                return left > 0 ? .sleep(nap(left)) : .release
            }
            working = false
            idleWaiters.forEach { $0.signal() }
            idleWaiters = []
            return .idle
        }
    }

    func work() async {
        while true {
            switch nextStep() {
            case .chores: await chores()
            case .engage: await engage()
            case .sleep(let nap): await nap.value
            case .watch(let nap):
                await nap.value
                // Woken early by an event: that comes first.
                if locked({ recording && checkedThisRecording }) { await recheck() }
            case .release: await release()
            case .idle: return
            }
        }
    }
}
