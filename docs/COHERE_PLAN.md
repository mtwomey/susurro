# Cohere Transcribe 2 — feasibility spike (BEA-932, parent BEA-924)

Status: IN PROGRESS — no go/no-go yet. This file is updated phase by phase on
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
| `AsrModels.modelsExist(at:version: .v2)` | true on the existing Susurro Parakeet dir | **false on the same dir** (now a "load-ready" check via `ModelCache.isCacheComplete`, repo path = parent + `repo.folderName`, plus vocabulary file) | **REGRESSION**: `susurro-cli --engine parakeet` with 0.18.7 fails "Parakeet model files missing or incomplete" on the same files 0.9.1 loads. Root cause not yet isolated (required-file set vs files on disk: Decoder/Encoder/JointDecision/Preprocessor.mlmodelc + parakeet_vocab.json). Must be fixed before any merge — existing users' downloads must keep working without re-download. |

Build: `swift build -c release` is green with the two ParakeetEngine edits.
Not yet run: `swift test`, `make app`, Whisper/Parakeet Fixtures diff against 0.3.0.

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
1. Isolate the `modelsExist(.v2)` regression (print required set vs disk).
2. Whisper + Parakeet Fixtures diff vs 0.3.0, `swift test`, `make app`.
3. Download Nano q8/f16; transcribe Fixtures/*.wav; cold/warm/RSS table vs Parakeet v2 and small.en.
4. Clean vs verbatim, auto-detect vs English-pinned.
5. 2B on 16 GB M2 Pro: download, cold compile time, latency; push-to-talk verdict.
6. Go/no-go, runtime, quant, model set.
