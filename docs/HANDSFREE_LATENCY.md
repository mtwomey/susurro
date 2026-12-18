# Hands-free latency: chunk length and pause vs accuracy (BEA-941)

Status: IN PROGRESS. The harness is built and the sweep is running. The results table and the
recommendation below get filled in from `results.jsonl`. No defaults have changed: that needs
the board's choice on BEA-941.

## Question

The board asked (BEA-630) whether hands-free could insert text more often without losing accuracy.
Current defaults (`PauseSegmenter.Config`): a chunk ends after a 1.0 s pause (`minPause`) or at
the 10 s cap (`maxSegment`). In 6 h of real use the board had 83 chunks, mean 4.7 s, and only 1 hit
the cap. So most of the wait is "speech until a 1 s pause", plus transcription.

## What exists today for forced cuts

When the cap forces a cut, `PauseSegmenter` already cuts at the quietest 20 ms frame, but it
searches the segment's whole second half (5 s of a 10 s cap, 2 s of a 4 s cap). The sweep adds a
measurement-only knob, `Config.capCutWindow` (`--cap-cut-window S` in the CLI), that searches only the
last S seconds instead. It is nil by default, so app behaviour is unchanged. Each cell is run with
nil and with 1.5 s.

## Method

`scripts/handsfree_latency_sweep.py <voice-dir> <out-dir> <susurro-cli>` replays sessions through
`susurro-cli --handsfree` (the app's PauseSegmenter + HandsFreeJoin + text stage):

- voice1/voice2: the board's 15 clips (`Fixtures/voice`, 51 s) stitched in forward and reverse
  order, with gaps cycling 0.3/0.7/0.9/1.3 s so some gaps fall each side of each `minPause`. That
  gives 2 x ~60 s.
- say1-3: three ~30 s continuous `say -r 185` passages with no paragraph pauses, so cap cuts
  happen. They include numbers (42 percent, extension 4471, PO 88213, January 15th).
- Audio stays in `~/.hermes/state/BEA-941/sweep/corpus` and is never committed.

The grid is maxSegment {4, 6, 8, 10} s x minPause {0.6, 0.8, 1.0} s x engine {Parakeet v2, Whisper
small.en, Cohere Nano q8}, plus capCutWindow 1.5 s at minPause 1.0 for each maxSegment.

Metrics per cell:

| metric | meaning |
|---|---|
| WER % | word error rate, case/punct-insensitive, vs the reference |
| fmt % | case/trailing-punctuation errors on correctly recognised words |
| join fmt % | the same, for the word on each side of a chunk join only |
| mid-cut | forced cuts landing on a frame above the speech threshold (cut inside a word) / forced cuts |
| num split | chunk joins with a digit on both sides |
| lat end (mean/p95) | seconds from a chunk's last speech to its text being inserted: the pause cut fires at lastSpeech + minPause and the cap at chunkStart + maxSegment, plus transcription and joint-clip time |
| lat word (mean/p95) | seconds from a word being spoken to insertion (lat end + half the chunk's speech span) |
| chunks/min | inserted chunks per minute of audio |

## Results

(pending)

## Live preview estimate

(pending)

## Recommendation

(pending: one default per engine, for the board to pick)
