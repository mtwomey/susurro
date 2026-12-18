# Cohere Transcribe 2 — feasibility spike (BEA-932, parent BEA-924)

Status: IN PROGRESS — FluidAudio upgrade path proven for Parakeet; Cohere measurements pending (BEA-925 harness); no go/no-go yet. This file is updated phase by phase on
`feature/BEA-924-cohere-transcribe`. Host: M2 Pro, 16 GB, macOS 26.6.2.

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

Coordination note: duplicate spike BEA-925 (older chain BEA-925..931) is running the
Cohere measurements (harness ~/Git_Repos/susurro-cohere-spike/cohere.py, notes FINDINGS.md;
baselines on the board's voice: Parakeet v2 6.9% WER / 0.093 s / 500 MB RSS,
small.en 16.7% / 0.211 s / 700 MB). Its numbers fold into sections 2-5 below rather than
being re-measured here.

## 2–5. Nano q8/f16, 2B, measurements, modes — NOT STARTED

Core ML repo layout (FluidInference/cohere-transcribe-2.0-nano-coreml): `q8/` and
`f16/` each ship encoder (`cohere_encoder`, `_v2`, `_v3`), decoders
(`cohere_decoder_cache_external_v3/v4/v5`, `v5_int8`), `cohere_cross_kv`,
`cohere_alignment_head`, `vocab.json`, `alignment_tokenizer.json`, as both
`.mlmodelc` and `.mlpackage`. Pitfall: `hf download --include "q8/*.mlmodelc/*"`
fetched only small files; use FluidAudio's own downloader or download by repo
subfolder next run.

Upstream numbers (FluidAudio Documentation/ASR/Cohere.md, M5 Pro, not yet
reproduced here): Nano max RSS ~80 MB, 147 s English in 1.7–2.3 s; 2.0 (2B)
FP16-only (INT8 breaks it), 3.7 GB encoder, ~4.2 GB RSS, ~1.3 s encoder per 35 s
window. API: `CoherePipeline.loadModels(encoderDir:decoderDir:vocabDir:model: .transcribe2Nano)`
then `transcribeLong(audio:models:language: nil|.english, transcriptMode: .clean|.verbatim)`;
note the FluidAudio default transcript mode is `.verbatim` — Susurro's default must pass `.clean`.

## Next steps
1. (done) `modelsExist(.v2)` regression root-caused and fixed.
2. Whisper Fixtures diff vs 0.3.0, `swift test`, `make app`.
3. Download Nano q8/f16; transcribe Fixtures/*.wav; cold/warm/RSS table vs Parakeet v2 and small.en.
4. Clean vs verbatim, auto-detect vs English-pinned.
5. 2B on 16 GB M2 Pro: download, cold compile time, latency; push-to-talk verdict.
6. Go/no-go, runtime, quant, model set.