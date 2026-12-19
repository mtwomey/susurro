# Susurro tests

All tests use swift-testing (`@Test`, `@Suite`, `@Test(arguments:)`) and live in
`Tests/SusurroTests`, grouped by feature:

| Folder | What it covers |
|---|---|
| `Pipeline/` | engine output → text: transcript filter, number formatting, post-processor, per-engine rules, pipeline goldens, timings |
| `TextAndInsertion/` | text stage, field context providers, dictation memory, cross-dictation joins, insert plan/executor/queue, piece typing |
| `HandsFree/` | hands-free state machine, session, pause segmenter, chunk joins, streaming typist |
| `LatchAndBridges/` | latch policy/session/tokens, Emacs and Obsidian bridges, transports, live bridge integration tests |
| `Engines/` | engine catalog, engine slot, model manager, Cohere and Parakeet engines, the recorder's start-time format check |
| `Settings/` | the `Settings` façade and `Tuning` defaults |

`TestSupport.swift` holds shared helpers (`repoRoot`), `Tags.swift` the tags below.
SwiftPM picks up new subfolders automatically.

## Running

```sh
swift test                                  # everything (~3 min build, ~5 s run)
swift test --filter HandsFreeSessionTests   # one suite (regex on suite/test names)
swift test --skip-build --filter decide     # rerun without rebuilding
```

The "Test run with N tests" line counts test functions; argument tables count once.

## Tags

| Tag | Meaning |
|---|---|
| `.timing` | depends on wall-clock time (deadlines, sleeps, timeouts) or burns seconds of CPU; may flake on a heavily loaded machine |
| `.integration` | talks to a live app or the network; disabled unless its environment variable is set |
| `.localFixtures` | needs audio that is not committed; cases skip themselves when the files are absent |

`swift test` has no tag filter on the command line (tags show in reports and can be
selected in Xcode test plans). To skip the timing tests from the CLI, skip by name:

```sh
swift test --skip 'slowServerHitsDeadline|timeoutKillsAndReturnsNil|capReturns|releaseWaitsForInFlightInsert|fixtureAudioChunks|deliverySizeDoesNotChangeChunks|finishFlushesRecorderRemainder|roundTripWithEmacsFraming'
```

## Integration tests (opt-in)

| Variable | Enables | Needs |
|---|---|---|
| `SUSURRO_EMACS_IT=1` | `EmacsLatchIntegrationTests` | a running Emacs server; uses a hidden scratch buffer |
| `SUSURRO_OBSIDIAN_IT=1` | `ObsidianLatchIntegrationTests` | Obsidian with the CLI enabled (`/usr/local/bin/obsidian`); uses a throwaway note |
| `SUSURRO_LIVE_DOWNLOAD=1` | `ModelManagerTests.liveParakeetDownloadLoadsWithFluidAudio` | network; downloads the Parakeet model |

Example: `SUSURRO_EMACS_IT=1 swift test --filter EmacsLatchIntegration`.

## Local fixtures

`DictationPipelineTests.handsFreeReplayGolden` replays recorded sessions:

- `handsfree_voice` reads `Fixtures/voice/*.wav` (Matthew's voice, never committed; only the
  main checkout has them).
- `handsfree_eval` reads the stitched sessions from `scripts/handsfree_join_eval.py`; set
  `HF_EVAL_DIR` to its output directory.

Missing WAVs are skipped silently, so a green run in a worktree or on CI does not prove
these goldens. Run `swift test` in the main checkout before a release.

## CI

CI runs plain `swift test`: integration suites are disabled (their variables are unset)
and the local-fixture cases skip because the WAVs are absent. Everything else must pass.
