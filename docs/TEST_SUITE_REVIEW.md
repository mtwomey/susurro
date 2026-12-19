# Test suite review (BEA-941, 2026-12-19)

Scope: all 45 files in `Tests/SusurroTests`, 377 tests, about 4,900 lines, on main 12c2d00. `swift test` takes 4.7 s.
Line coverage of SusurroCore is 75%. The app target (`Sources/Susurro`: AppDelegate, DictationController, menus) has no unit tests at all.

Every file was read alongside the production code it exercises. Before a test is called "dead", the symbol was
grepped in `Sources/`. Findings are evidence-based (file:line and test names are in the per-area tables below).

## Headline

The suite is healthy: there are no flaky failures, it runs fast, and most tests guard live behaviour. The fat is concentrated in a few places:

| Category | Tests | Notes |
|---|---|---|
| Tests of code the app never calls | ~60 | Dormant latch features: LatchPassiveLearning (17), LatchSelfTest (9), RemoteLatchAllowlist resolve/cache (8 of 10). Also ITermScript (6), SpacingRule (10), GatedChunk (2), the LatchDelivery.actions asserts (3) and a 1+1 placeholder (1). |
| Exact or near duplicates | ~15 | See "Duplicates" below. |
| Trivial constant checks | ~8 | defaultsMatchBoard, subsystemFallsBackToBundleID, constantsDefinedOnce, literal menu strings, ... |
| Near-identical tests that should be argument tables | ~90 → ~25 | Same assertions, different inputs. One `@Test(arguments:)` reports each row separately. |
| Misplaced tests (wrong file or suite) | ~10 | Settings test in StreamingFoundation, DictationMemory tests in HandsFreeJoin/CrossDictationJoin, EngineAwareFilter in ParakeetPostProcessing, two suites in TextHandlingTests.swift, ... |

The net effect of doing everything: about 377 → ~250 test functions with the same or better protection. Run time barely changes (it is already 4.7 s; 3 timing tests take about 4 s of that).

## Dead production code found (tests pin code nobody calls)

Verified by grep: none of these is referenced from `Sources/Susurro` or `Sources/susurro-cli`.

- `SpacingRule.needsLeadingSpace` (superseded by TextHandlingStage): 10 tests.
- `GatedChunk` (the app gates with `gate.isCurrent` directly): 2 tests test a mirror, not the real path.
- `LatchDelivery.actions(for:sent:pin:)`: 3 test asserts.
- `ITermScript` (codec only, never wired): 6 tests.
- Latch v2 groundwork that was never switched on: `LatchSelfTest`/`LatchSelfTestStore` (BEA-693, 9 tests), `LatchPassiveLedger`/`classify`/`shouldAttempt` (BEA-694, 17 tests), `RemoteLatchAllowlist`/`RemoteLatchAllowlistCache` (BEA-692, `trustedKeys` empty, 8 tests).
- `StreamingTypist.adopt(streamed:)` and `reset(lead:)`: no callers and no tests.
- `EngineCapabilities.doesITN`, `supportsPrompt`, `streaming`: flags nobody reads.

Decision needed: delete the dormant latch features (code and tests), or keep them as parked work. Either way, the tests should not
count as protecting the shipped app.

## Duplicates (remove one of each pair)

- TextHandling `repeatedPhraseWithoutPositionDoesNotGuess` and `ambiguousAnchorWithReadableValueIsUnknown`.
- StaleMemory and WarpHistoryAnchor: 3 tests duplicate each other or TextHandling (same scenarios, same path).
- DictationMemory `singleCharacterTextReturnedInFull` and `recordedTailReturnedForSamePID`.
- EmptyFieldEcho line 73 and line 53: an identical assertion.
- HandsFreeMachine `repeatedLatchTapIsHarmless` and the second half of `modeTapIgnoredWithoutPTTHeld`.
- TranscriptFilter `silenceHallucinationBecomesEmpty` and EngineAwareFilter `whisperDefaultStillStripsTokens`.
- Cohere/Parakeet number-rule tables: 5 identical rows (Cohere runs the Parakeet rules first, so it is the same path).
- PostProcessor, Parakeet and Cohere trigger tables: 3 or 4 identical rows ("new line", "period", the question before another trigger).
- ParakeetEngine `engineKindInferredFromPath` and CohereEngine `engineSelectionByPath`.
- LatchTests, BridgeCodec, ITermScript and BridgeRegistry: allowlist and pill strings asserted 2–3 times.
- ModelManager: the parakeet size and the whisper id list are asserted twice; the "small.en" default appears 3 times.

## Gaps (live behaviour with no test)

Priority order, tied to what shipped in 0.3.x:

1. **Streaming in the app**: the preview pump, the AX guard, and commit reconcile in DictationController/AppDelegate. These are only replay-tested in core; the app target has no tests. Extracting the guard decision into SusurroCore would make it testable.
2. **AudioRecorder** (0% coverage; it was the 0.3.2 AirPods bug). The format check could be made testable with an injected format pair.
3. **InsertPlan.make**: the cross-dictation branch (every test passes `cross: nil`), the shown-mark retract branch, `secureInput`, and `Join.init(HandsFreeStep)`.
4. **PauseSegmenter at the new 0.8 s default**: tests use 0.3 s and 1.0 s gaps. Add 0.7 s (no cut) and 0.9 s (cut).
5. **The formatNumbers toggle versus Parakeet**: the docs say the toggle covers every engine, but ParakeetNumberRules always runs. Decide which is right and pin it.
6. Smaller gaps: CohereEngine's silence early-return, ModelManager.download with a stubbed session, PieceTyper with a failed post, InsertExecutor with no frontmost app, the HandsFreeMachine warningLead clamp, AXSelectedTextBridge, and the Cohere rows in the catalog and menu tests.

## Stale comments found

- `Settings.streamWhileSpeaking` docstring says "off by default"; the default is on.
- HandsFreeSessionTests:39 says "> 1 s minPause"; the default is now 0.8 s.

## Integration and opt-in tests

The Emacs and Obsidian live tests and the 464 MB Parakeet download test are env-gated (`SUSURRO_EMACS_IT`, `SUSURRO_OBSIDIAN_IT`,
`SUSURRO_LIVE_DOWNLOAD`). CI never runs them. The Emacs test builds its own markers, so the real `EmacsLatchLisp.pin` is never run live.
The voice-clip goldens run only where `Fixtures/voice/*.wav` exist (the main checkout), not in CI or worktrees.

## Proposed revamp (for board choice)

1. **Prune.** Delete the PlaceholderTests and SpacingRule tests and code, the GatedChunk test and type, the ~15 duplicates and the trivial constant checks.
2. **Dormant features (board call).** Either delete the latch v2 groundwork and the iTerm codec with their ~40 tests, or move them to a clearly named `Parked` test target that runs but is reported separately.
3. **Consolidate.** Turn the ~90 near-identical tests into ~25 argument tables. Each row still fails separately.
4. **Reorganise by feature.** Files map to what the app does today: Dictation pipeline, Text handling and insertion, Hands-free (machine, segmenter, join, streaming), Latch and bridges, Engines and models, Settings. Misplaced tests move with their feature.
5. **Fill the top gaps.** Gaps 1–5 above, starting with the streaming guard and the recorder format check, since those are the 0.3.x risk areas.
6. **Tag slow and opt-in tests.** Use `.tags(.timing)`, `.tags(.integration)` and `.tags(.localFixtures)` so it is visible what CI does and doesn't run.

## Outcome (branch `next`, board comment be3b0143)

Done in 6 commits, 8675420..5d0c2df: 377 → 263 test functions, all passing in about 4.6 s.
1. Removed the unused code and its tests (377 → 324).
2. Removed the duplicates and trivial checks (→ 308).
3. Merged near-identical tests into argument tables (→ 246 functions, 288 cases).
4. Reorganised the tests into feature folders: Pipeline, TextAndInsertion, HandsFree, LatchAndBridges, Engines and Settings.
5. Added tests for the gaps (→ 263): the 0.8 s pause boundary, the AudioRecorder format check (via a pure `AudioRecorder.validate`), the InsertPlan cross-join and shown-mark branches, and the PieceTyper, InsertExecutor, HandsFreeMachine and DictationMemory gaps.
6. Tagged the tests `.timing`, `.integration` and `.localFixtures`, documented in Tests/README.md.

Still open:
- The streaming guard in the app target is untested; testing it needs an app-target refactor.
- CohereEngine's silence path is untested because it needs a loaded model. The speech-energy check it uses is tested.
- The Format Numbers vs Parakeet question is undecided, so behaviour is unchanged.
