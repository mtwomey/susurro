import Testing

/// Test tags (see Tests/README.md). Filter with `swift test --filter` on a
/// test name, or skip a tag with `swift test --skip-tag <name>` (Xcode test
/// plans can include/exclude tags too).
extension Tag {
    /// Depends on wall-clock time (deadlines, sleeps, timeouts) or takes
    /// seconds of CPU; can flake on a heavily loaded machine.
    @Tag static var timing: Self
    /// Talks to a live app or the network; opt-in via an environment variable.
    @Tag static var integration: Self
    /// Needs audio that is not committed (Fixtures/voice WAVs or HF_EVAL_DIR);
    /// cases skip themselves when the files are absent.
    @Tag static var localFixtures: Self
}
