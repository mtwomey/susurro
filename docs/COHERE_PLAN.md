# Cohere Transcribe 2 — spike and as-built (BEA-932..936, parent BEA-924)

As-built (BEA-936): shipped as the optional catalog model `cohere-transcribe-2-nano` (Nano q8,
528 MB, Apple Silicon only) on FluidAudio 0.18.7. Menu settings Language (English default /
Auto-detect) and Transcript (Clean default / Verbatim); first load ~30 s with a toast; Whisper
small.en stays the default and existing `activeModelID` is untouched. Help, About (Apache-2.0
credit), README, ARCHITECTURE and Support/ThirdPartyNotices.txt are updated; the notices now also
carry the code FluidAudio 0.18 links in (NemoTextProcessing, TTS text frontends). See section 8.

Status: **DONE — GO for Cohere 2.0 Nano q8 via FluidAudio `CoherePipeline`** as an opt-in
engine; Whisper small.en stays the default. Nano f16 gives no gain over q8. **The 2B does not ship**:
measured ~32 s per call on a 2.6 s clip and 1.5-2.3 GB RSS on this machine. Host: M2 Pro, 16 GB, macOS 26.6.2.

Harness (outside the repo): `~/Git_Repos/susurro-cohere-spike` — `base.py` (Whisper/Parakeet via
main's susurro-cli), `cohere.py <model-dir> <clean|verbatim> <tag> [2.0-nano|2.0]` (fluidaudiocli
v0.18.7 release build, `/usr/bin/time -l` for RSS), WER via `scripts/ab_engines.py` `norm()/edits()`.
Clips: board voice `Fixtures/voice` (15 clips, 144 words, not committed), `say` A/B `Fixtures/ab`
(11 clips, 166 words), plus `Fixtures/*.wav`.

## 1. FluidAudio 0.9.1 -> 0.18.7 (done, run 1)

Package.swift pin bumped to `exact: "0.18.7"` (FluidAudio a4a26795).

| Area | 0.9.1 | 0.18.7 | Impact on Susurro |
|---|---|---|---|
| Min OS | macOS 14 | macOS 14 (iOS 17) | none; Susurro is macOS 15 |
| Swift tools | 6.0 | 6.0 | none |
| New dependency | — | `NemoTextProcessing` binary xcframework (94 MB zip, text-processing-rs v0.3.4), linked on macOS | bigger first resolve; check `make app` bundling/signing + app size |
| `AsrManager.initialize(models:)` | present | removed -> `loadModels(_:) async` (or `init(config:models:)`) | ParakeetEngine patched |
| `AsrManager.transcribe(_:source:)` | `source: .microphone` | `source:` removed; caller passes `decoderState: inout TdtDecoderState` | patched: fresh `TdtDecoderState.make()` per utterance (same as 0.9.1's per-call reset) |
| `AsrModels.load(from:version:)` | — | adds `encoderPrecision:` (default `.int8`), `encoderComputeUnits:`, `progressHandler:` | compiles unchanged |
| Default cache dir | `~/Library/Application Support/FluidAudio/Models/<repo>` | same (`MLModelConfigurationUtils.defaultModelsDirectory`) | unchanged; Susurro uses its own `.../Susurro/models/` dir anyway |
| v2 model folder name | `parakeet-tdt-0.6b-v2-coreml` | `Repo.folderName` now strips `-coreml` -> `parakeet-tdt-0.6b-v2`; `modelsExist` and `load(from:)` both resolve `parent + folderName` | **Root-caused and fixed (run 2).** With 0.18.7 `modelsExist(.v2)` looked in `.../models/parakeet-tdt-0.6b-v2` (instrumented: all 5 files "incomplete" there) and `load(from:)` would have re-downloaded ~450 MB. ParakeetEngine now checks the 5 files itself and calls `AsrModels.loadLocal(from:version: .v2)` (exact directory, never downloads). Existing users' folder keeps working, no migration. FluidAudio's own default cache for v2 is now `App Support/FluidAudio/Models/parakeet-tdt-0.6b-v2` (EngineCatalog's `extraLookupPaths` entry still points at the old `-coreml` name; harmless, but add the new name in BEA-933). |

Build: `swift build -c release` is green with the ParakeetEngine edits.

Parakeet A/B on Fixtures (clip1-3, smoke; old = main 0.3.0 binary with 0.9.1,
new = this branch with 0.18.7, same app model dir): **transcripts identical**.
Warm per-clip 0.09-0.19 s (old) vs 0.08-0.11 s (new); load 0.84 s vs 0.35 s
(warm Core ML cache, single run each — indicative only).

### No-regression proof (BEA-933, 2026-12-18)

Old = main 0.3.0 (8e2001d, FluidAudio 0.9.1) `susurro-cli`; new = this branch (FluidAudio 0.18.7)
release build. Both run without `--model`, so they load the existing users' model dir
(`~/Library/Application Support/Susurro/models/`), on `Fixtures/clip1-3.wav` + `smoke.wav`.

| Check | Result |
|---|---|
| Parakeet v2 transcripts, old vs new | `diff` empty — **identical** (4/4 clips) |
| Whisper small.en transcripts, old vs new | `diff` empty — **identical** (4/4 clips) |
| Parakeet model dir | new build loads `.../Susurro/models/parakeet-tdt-0.6b-v2-coreml` in place (0.40 s warm); no download, no new folder under `FluidAudio/Models/`, no file mtimes changed |
| Settings | untouched: no settings code changed; `activeModelID` keeps its value (`parakeet-tdt-v2` on this Mac) |
| `swift test` | 340 tests / 50 suites passed |
| `make app` | builds and signs (`codesign --verify --strict` OK); FluidAudio + NemoTextProcessing link statically (no extra frameworks in `otool -L`); app 6.3 MB -> 26 MB |

Both old and new print the same pre-existing Core ML line
(`E5RT encountered an STL exception ... slice_by_index: zero shape error`) on stdout; harmless.

Code/test changes for the upgrade beyond `ParakeetEngine`: the live-download test ported to the
0.18 API (`loadLocal` + `loadModels` + `TdtDecoderState`); the test that tied Susurro's folder
name to FluidAudio's `Repo.folderName` replaced by one pinning `parakeet-tdt-0.6b-v2-coreml`
(existing installs; the names are decoupled by `loadLocal`); the CLI's dev fallback lookup also
tries FluidAudio 0.18's own `FluidAudio/Models/parakeet-tdt-0.6b-v2`.
`Support/ThirdPartyNotices.txt` regenerated (FluidAudio 0.18.7). Open for the docs phase: the new
`NemoTextProcessing` xcframework (FluidInference/text-processing-rs v0.3.4) ships no licence file in
the artifact and its symbols don't appear in the app binary (`strings` finds none — likely dead-stripped,
Susurro doesn't call it); confirm its licence before release and add a notice if it is linked.


## 2-3. Measurements (Nano q8 vs Parakeet v2 vs Whisper small.en)

| | Parakeet v2 | Whisper small.en | Cohere 2.0 Nano q8 (clean) | Nano f16 | 2.0 (2B) f16 |
|---|---|---|---|---|---|
| WER, board voice (144 words) | **6.9%** (10) | 16.7% (24) | 25.7% (37), see note | 25.7% (37) | 4 edits on the first 6 voice clips (run stopped: too slow to finish) |
| WER, `say` clips (166 words) | **2.4%** (4) | 11.4% (19) | 3.0% (5) | 3.0% (5) | not run (too slow) |
| Warm latency per clip | 0.06-0.13 s (mean 0.080) | 0.15-0.41 s (mean 0.215) | 0.12 s (2 s clip) - 0.34 s (15 s clip) | 0.12 s (2 s) - 0.32 s (15 s), same as q8 back-to-back (q8 0.11-0.31 s) | **~31.6 s per call** on a 2.6 s clip ((wall repeat 3 - wall repeat 1)/2 = (98.7-35.5)/2); upstream M5 Pro claims ~1.3 s/35 s window |
| Cold load incl. first ANE compile (Core ML cache cleared, whole process) | 23.2 s | n/a (Metal, ~0.7 s) | **29.2 s** (31.2 s in the harness run) | 38.0 s | 66.6 s (smoke.wav, one call included) |
| Warm load | 0.4-0.6 s | 0.79 s | 0.3-0.5 s (whole process 0.78 s) | whole process 0.43-0.69 s | ~4 s (35.5 s process - 31.6 s call) |
| Peak RSS warm / during cold compile | 85-93 MB / 496 MB | 707 MB | 73-80 MB / 423 MB | 73 MB median / 569 MB | 1.5-1.6 GB warm / 2.3 GB cold |
| Download (runtime files) | 443 MB | 465 MB | 528 MB (encoder_v3 360 MB + decoder_v4 168 MB + vocab) | 885 MB (717 + 168) | 4.25 GB (3.95 GB + 302 MB) |

Latency method: (wall with `--repeat 11` - wall with `--repeat 1`) / 10 per clip. Cold numbers:
`~/Library/Caches/<binary>/com.apple.e5rt.e5bundlecache` moved aside, one run, then a warm run.

Voice-WER note: 24 of Nano's 37 edits are numbers spelled out in clean mode ("three thirty p.m.",
"January twenty second") where references/Parakeet use digits, inconsistently (same run wrote "18%",
"$479.50"); 12 more are one self-correction take (v08) that clean mode does not retract. Excluding
those, Nano is about level with Parakeet on the board's voice. On `say` clips it ties Parakeet
(correct "Dagster", "DBT", "Argo CD", "GGUF", "Llama.cpp", spoken quote/comma handling). Errors:
"poster's" (Postgres), "launch DP list" (launchd plist), "Demon" (daemon).

Fixtures/*.wav eyeball (Nano q8, clean, en) vs Parakeet v2:
- clip1: "…around **9 45** a.m." (Parakeet "9:45 a.m."); rest identical.
- clip2: "…update the **launch DP list** and rebuild **Whisper CPP** with Metal Acceleration." (Parakeet "Launch DD list", "whisper CPP").
- clip3: "Add a comment that says, quote, This is a temporary workaround, end quote, comma, then file a ticket, period." — spoken punctuation kept as words (Parakeet same).
- smoke: "The meeting is at **3 30** p.m. …" (Parakeet "3:30 p.m."). Times lose the colon: needs a post-processing rule or ITN.

Nano f16 vs q8: **transcripts identical on all 25 harness clips** (board voice + `say`), same warm
latency, but +357 MB download, +7 s cold compile and +146 MB peak RSS during the compile. Ship q8 only.

## 4. Modes and language

- Clean vs verbatim: identical output on every clip tested (no fillers in them). Filler-heavy test
  is a BEA-934 check; default stays clean (FluidAudio's default is `.verbatim`, so Susurro must pass
  `.clean` explicitly).
- Auto-detect: French and German `say` clips transcribed correctly in their language with
  `--language auto` ("…demain soir à 20h.", "…bis Freitag um 10 Uhr."). English clips gave
  identical output with `auto` and `en`.
- English-pinned (`--language en`) on French/German audio still outputs French/German — it does not
  translate or garble, so pinning English is safe for English users and costs nothing for them.
  Pinned mode is still preferable for short clips (upstream: detection is reliable at >= 4 s).

## 5. 2B (cohere-transcribe-2.0) — measured, does not ship

Download 4.25 GB (encoder_v3 3.95 GB, SHA-256 verified against the HF LFS oid, + decoder_v4 302 MB).
On this M2 Pro 16 GB: cold first load 66.6 s, peak RSS 2.3 GB cold and 1.5-1.6 GB warm, and
**~31.6 s per call for a 2.6 s clip** (Nano q8: 0.11 s). The harness managed 6 clips in 7 minutes
before it was stopped; accuracy on those was fine (4 edits, numbers spelled out like Nano). Whatever
the cause (likely the FP16 encoder not landing on the ANE on M2, versus upstream's M5 Pro figures),
it is ~300x too slow for push-to-talk. Verdict: **no 2B in Susurro.** Revisit only with a faster
export or newer hardware data.

Download pitfall: a parallel ranged fetch silently left one part short (61 MB of 165 MB) and the
script still exited 0; the 2B first run then produced empty output at 19 MB RSS. Verify part sizes
and the LFS SHA-256 before measuring.

## 6. Fallback runtimes

Not needed: FluidAudio works first time for Nano. mlx-audio-swift / cohere-metal / GGUF not evaluated.

## Go / no-go and recommendation

- **GO**: FluidAudio 0.18.7 `CoherePipeline`,
  `model: .transcribe2Nano`, **q8** (INT8 encoder_v3 + FP16 decoder_v4), language default `en`
  with an auto-detect setting, transcript mode `.clean` default with verbatim as a setting.
- Optional engine; Parakeet v2 remains the default and existing `activeModelID` untouched.
- BEA-934 must handle: cold first load ~30 s (use EngineState loading), time formatting
  ("3 30 p.m."), spelled-out numbers (consider NemoTextProcessing ITN, already linked by 0.18).
- No blocker.

## Remaining
1. (done) Nano f16 row.
2. (done) 2B measured: no ship.
3. Whisper A/B, `swift test`, `make app` after the upgrade — BEA-933.
## 7. Text handling and hands-free (BEA-935)

Cohere Nano q8 output runs through the unchanged engine-agnostic pipeline (TranscriptFilter ->
PostProcessor -> TextHandlingStage -> join rules). Capabilities: `emitsPunctuation`, no ITN,
no bracket tokens (brackets are kept as text, as for Parakeet). Measured with `susurro-cli
--post` / `--handsfree` on Fixtures/punct, Fixtures/ab and `say` clips:

| Case | Raw Cohere (clean, en) | Before BEA-935 | After |
|---|---|---|---|
| 0.2 s digital silence | `Yeah.` | `Yeah.` typed | "" (gate) |
| 50 ms faint noise | "" / `[a]` (auto) / `I mean, it's a bit of a...` (verbatim) | typed | "" (gate) |
| 2 s silence, 60 Hz hum, white noise, click | "" | "" | "" |
| 0.4-0.6 s "yes" / "OK" / "Hi there" | `Yes.` / `Okay.` / `Hi there!` | same | same |
| "Is it ready question mark" | `Is it ready? Question mark.` | `Is it ready??` | `Is it ready?` |
| "Buy milk comma eggs comma and bread period" | `Buy milk, comma, eggs, comma, and bread, period.` | `Buy milk, eggs, and bread.` | same |
| "First line new line second line" | `First line, new line, second line.` | `First line\nsecond line.` | same |
| "He said quote hello end quote and left" | `He said, "quote hello." End quote, and left.` | `He said, "hello." and left.` | same (Parakeet: `He said "hello" and left.`) |

Changes:
- `CohereEngine.hasSpeechEnergy`: Cohere's decoder invents text on near-empty input, so clips
  under 0.1 s, or with no 20 ms frame above RMS 0.004 (PauseSegmenter's floor), return "" without
  running the model. Cohere-only; whisper/Parakeet untouched.
- PostProcessor step 0b: a `?`/`!` directly before the trigger for that same mark is dropped
  (the trigger supplies it once). Other marks ahead of triggers are kept as before. No whisper or
  Parakeet golden contains `??`/`!!`, and all four existing goldens still pass.
- Goldens `Fixtures/golden/post_cohere_{punct,ab,spoken}.tsv` (raw<TAB>processed) run in
  `DictationPipelineTests.postGolden`; `CohereTextHandlingTests` covers the gate and triggers.
- Hands-free (`--handsfree`, stitched clips with 1.2-1.5 s pauses): sentence breaks detected,
  `Note: Call the plumber tomorrow. Wait! That is wrong. Yes.` and
  `Buy milk, eggs, and bread. Is it ready? Yes.` Joins, leading space and latch/caret typing are
  engine-agnostic (they see only text), so Cohere inherits them; the 10 s cap is `PauseSegmenter.maxSegment`,
  independent of the engine (forced-cut check below). Live app typing is the board's dogfood step (BEA-937).

Residual: the quote trigger keeps Cohere's comma/period inside the pair (`He said, "hello."`);
readable, so left as is.

Forced cut (14 s run-on sentence, no pause > 0.8 s): the 10 s cap split it as
`...from the platform team.` | `And the staging cluster...`; the joint clip decided
`continuation`, typed `...from the platform team and the staging cluster is busy with the load
tests all week long.` (mark dropped, "And" lowercased).

## 8. As-built: menu, Help, About, licences, docs (BEA-936)

| Area | As built |
|---|---|
| Model menu | Section "Cohere Transcribe (Apple Silicon)": `cohere-transcribe-2-nano` 528 MB, note "14 languages, auto-detect, clean or verbatim"; indented settings Language: English / Auto-detect and Transcript: Clean / Verbatim (keep fillers) (BEA-934). Hidden on Intel. |
| Settings | UserDefaults `cohereLanguage` (default `en`) and `cohereTranscriptMode` (default `clean`); a change reloads the engine only when Cohere is active. |
| First load | Loading toast says ~30 s for Cohere (~20 s Parakeet); menu bar shows the hourglass meanwhile. |
| Help | Model section describes Cohere, its size and both settings; About and Menu bar icon sections mention the Apache-2.0 credit and the ~30 s first load. |
| About | Adds `ModelManager.cohereAttribution` (Cohere Transcribe 2.0 Nano © Cohere, Apache 2.0, Core ML conversion by FluidInference) under the Parakeet credit. |
| Licence notices | `scripts/gen_third_party_notices.sh` / `Support/ThirdPartyNotices.txt`: Cohere weights entry; plus code FluidAudio 0.18.7 links into its library product that 0.9.1 did not: NemoTextProcessing (text-processing-rs xcframework, Apache 2.0, with its NeMo/rustfst notices), LuxTTS English G2P resources, Japanese and Spanish/French TTS text frontends. Not added: `KokoroANE-v3/` (covers downloadable TTS model conversions Susurro never fetches). |
| Docs | README (intro, features, model table, Cohere paragraph, attribution, docs index), ARCHITECTURE (overview, code map, CLI, catalog table, load times, storage), this file. |
| Defaults | Whisper small.en default unchanged; existing `activeModelID` untouched; 2B not offered. |
