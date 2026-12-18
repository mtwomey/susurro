# Cohere Transcribe 2 plan (BEA-925 spike)

Status: partial spike, 2026-12-18. Measured: Cohere 2.0 Nano q8 (FluidAudio v0.18.7, clean and verbatim mode; the transcripts were identical on these clips because none contain fillers) against Parakeet v2 and Whisper small.en on the board's voice clips and the `say` A/B clips. Not yet measured: Nano f16, the 2B model, a filler-heavy clip to show clean vs verbatim, and a true cold (first ANE compile) load time. The FluidAudio runtime works, so no alternative runtime was tried.

Machine: M2 Pro, 16 GB, macOS 26.6.2. Harness scripts live outside the repo (`~/Git_Repos/susurro-cohere-spike`: `base.py`, `cohere.py`, `timing.py`). WER uses `scripts/ab_engines.py`'s `norm()`/`edits()`. The voice clips stay local and are not committed.

## Measurements

| | Parakeet v2 (0.9.1) | Whisper small.en | Cohere 2.0 Nano q8 (clean) |
|---|---|---|---|
| WER, board voice (15 clips, 144 words) | **6.9%** (10) | 16.7% (24) | 25.7% (37), see note |
| WER, `say` clips (11 clips, 166 words) | **2.4%** (4) | 11.4% (19) | 3.0% (5) |
| Warm latency per clip | 0.06–0.13 s (mean 0.080) | 0.15–0.41 s (mean 0.215) | 0.12 s (1.8–2.6 s clips) to 0.34 s (15 s clip) |
| Warm load | 0.42 s | 0.79 s | about 0.3–0.5 s (a whole process run is 0.37–0.69 s) |
| Peak RSS, warm | 93 MB | 707 MB | 73–80 MB (409 MB on the first run, during the ANE compile) |
| Download (on disk) | 443 MB | 465 MB | 528 MB (q8 encoder_v3 360 MB + decoder_v4 168 MB + vocab) |

How the latency was measured: the Cohere CLI only logs to os_log in release builds, so warm latency = (wall time with `--repeat 11` − wall time with `--repeat 1`) / 10 per clip.

Note on the voice WER: 24 of Nano's 37 edits are numbers written out as words in clean mode ("three thirty p.m.", "one thousand two hundred and fifty", "January twenty second"), while the references and Parakeet mostly use digits. Nano is inconsistent here: in the same run it wrote "18%", "$479.50" and "12 minutes". Another 12 edits are v08, a self-correction take ("…two forty-five. This one's messed up. The server rebooted at two forty-seven…"). Clean mode removes fillers but not spoken retractions; Whisper also kept the false start. Excluding number formatting and v08, Nano's word errors on the board's voice are about the same as Parakeet's. On the `say` clips (technical terms, punctuation) it ties Parakeet: correct "Dagster", "DBT", "Argo CD", "GGUF", "Llama.cpp", and spoken "quote … end quote, comma" handled. Errors: "poster's" for Postgres, "launch DP list" for launchd plist, "Demon" for daemon. Capitalisation and punctuation are good on every clip.

## FluidAudio upgrade impact (0.9.1 → 0.18.7)

- `.transcribe2Nano` first ships in v0.18.6. `CoherePipeline` first shipped in v0.14.0, but only for the 03-2026 model. Pin exact `0.18.7`. The upgrade spans 687 commits. Swift tools 6.0 and macOS 14 are unchanged.
- Parakeet API breaks in `Sources/SusurroCore/ParakeetEngine.swift`:
  - `AsrManager` is now an actor.
  - `initialize(models:)` becomes `loadModels(_:)`.
  - `transcribe(_:source:)` becomes `transcribe(samples, decoderState: &TdtDecoderState)`.
  - `AsrModels.load` / `modelsExist` gain `encoderPrecision` (default `.int8`).
- Existing-user risk: in 0.18.x `modelsExist(at:version: .v2)` is a "load-ready" check and may reject the v2 directory that 0.9.1 loads. Users would then be pushed to re-download. This must be resolved and verified with the A/B bar before merging (susurro-development skill, `references/fluidaudio-upgrade.md`).
- New binary dependency: `NemoTextProcessing.xcframework`. Check `make app` bundling, signing and app size.
- The Parakeet no-regression A/B (old vs new binary, same clips) is required. Parakeet transcripts after the upgrade have not been compared yet.

## Recommendation

1. Runtime: FluidAudio `CoherePipeline`. Susurro already uses it, it ran first time, warm memory stays under 100 MB, and the latency is fine for dictation. mlx-audio-swift, cohere-metal and GGUF were not needed.
2. Model: offer Nano q8 (`model: .transcribe2Nano`, default decoder v4, `--language en`), with clean mode on by default. Keep Parakeet v2 as the default engine for now: on the board's voice it formats numbers the way the references do and it is about 2–3× faster. Nano is a strong opt-in: technical vocabulary, filler removal, 14 languages, no hallucination on silence.
3. 2B: don't ship yet. It is FP16 only, a ~4 GB download and ~4.2 GB RSS upstream, which is heavy on a 16 GB machine. Upstream says the English WER gain over Nano is small. Revisit after a measured run.
4. Number formatting: Nano clean mode often spells numbers out. If it is shipped, decide whether Susurro adds inverse text normalisation (FluidAudio 0.18 bundles NemoTextProcessing) or just documents the behaviour.

## Remaining work

- Measure clean vs verbatim on a filler-heavy recording, Nano f16 and the true cold ANE compile time (clear the Core ML cache, time the first load).
- Do the 2B decision run if the board wants it.
- Run the Parakeet A/B after the upgrade.
- Try ITN on Nano output.
