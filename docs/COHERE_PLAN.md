# Cohere Transcribe 2 — feasibility spike (BEA-932 + BEA-925, parent BEA-924)

Status (run 4): **GO for Cohere 2.0 Nano q8 via FluidAudio `CoherePipeline`**, as an
opt-in engine; Parakeet v2 stays the default. Nano f16 measured (no gain over q8). Only the 2B
row is still pending (4.25 GB download finishing; HF throughput 1-5 MB/s here); the 2B verdict
below is provisional until it is measured. Host: M2 Pro, 16 GB, macOS 26.6.2.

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
Not yet run: Whisper A/B, `swift test`, `make app` (NemoTextProcessing bundling) — BEA-933 scope.


## 2-3. Measurements (Nano q8 vs Parakeet v2 vs Whisper small.en)

| | Parakeet v2 | Whisper small.en | Cohere 2.0 Nano q8 (clean) | Nano f16 | 2.0 (2B) f16 |
|---|---|---|---|---|---|
| WER, board voice (144 words) | **6.9%** (10) | 16.7% (24) | 25.7% (37), see note | 25.7% (37) | pending |
| WER, `say` clips (166 words) | **2.4%** (4) | 11.4% (19) | 3.0% (5) | 3.0% (5) | pending |
| Warm latency per clip | 0.06-0.13 s (mean 0.080) | 0.15-0.41 s (mean 0.215) | 0.12 s (2 s clip) - 0.34 s (15 s clip) | 0.12 s (2 s) - 0.32 s (15 s), same as q8 back-to-back (q8 0.11-0.31 s) | upstream ~1.3 s encoder/35 s window + 8.5 ms/token (M5 Pro) |
| Cold load incl. first ANE compile (Core ML cache cleared, whole process) | 23.2 s | n/a (Metal, ~0.7 s) | **29.2 s** (31.2 s in the harness run) | 38.0 s | upstream "minutes" |
| Warm load | 0.4-0.6 s | 0.79 s | 0.3-0.5 s (whole process 0.78 s) | whole process 0.43-0.69 s | pending |
| Peak RSS warm / during cold compile | 85-93 MB / 496 MB | 707 MB | 73-80 MB / 423 MB | 73 MB median / 569 MB | upstream ~4.2 GB |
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

## 5. 2B (cohere-transcribe-2.0)

Provisional: **do not ship the 2B.** FP16 only (INT8 destroys its output upstream), 4.25 GB download,
~4.2 GB RSS upstream, cold ANE compile measured in minutes upstream; on a 16 GB machine that is a
quarter of RAM resident for a push-to-talk app, and Nano already ties Parakeet on technical
vocabulary. To be confirmed with a measured run on this machine (download in progress).

## 6. Fallback runtimes

Not needed: FluidAudio works first time for Nano. mlx-audio-swift / cohere-metal / GGUF not evaluated.

## Go / no-go and recommendation

- **GO** (2B row still to be confirmed): FluidAudio 0.18.7 `CoherePipeline`,
  `model: .transcribe2Nano`, **q8** (INT8 encoder_v3 + FP16 decoder_v4), language default `en`
  with an auto-detect setting, transcript mode `.clean` default with verbatim as a setting.
- Optional engine; Parakeet v2 remains the default and existing `activeModelID` untouched.
- BEA-934 must handle: cold first load ~30 s (use EngineState loading), time formatting
  ("3 30 p.m."), spelled-out numbers (consider NemoTextProcessing ITN, already linked by 0.18).
- No blocker.

## Remaining
1. (done) Nano f16 row.
2. 2B row (`cohere.py <big>/f16 clean big-clean 2.0`), confirm the no-ship verdict.
3. Whisper A/B, `swift test`, `make app` after the upgrade — BEA-933.