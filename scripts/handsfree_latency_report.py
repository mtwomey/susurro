#!/usr/bin/python3 -I
"""Markdown report for the BEA-941 hands-free latency sweep.

Reads <out-dir>/results.jsonl + raw_*.jsonl written by handsfree_latency_sweep.py
and prints, per engine, the sweep table with latency split into the voice
sessions (the board's real clips with natural pauses) and the continuous `say`
passages (cap-cut heavy), plus a live-preview cost estimate.

usage: handsfree_latency_report.py <out-dir>
"""
import json, os, sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import handsfree_latency_sweep as h

PREVIEW_STEP = 1.5  # s between provisional transcripts in a live preview

def main():
    out = sys.argv[1]; corpus = os.path.join(out, "corpus")
    sessions = json.load(open(os.path.join(corpus, "references.json")))
    audio = {f: h.read(os.path.join(corpus, f)) for f in sessions}
    rows = [json.loads(l) for l in open(os.path.join(out, "results.jsonl"))]
    engines = []
    for r in rows:
        if r["engine"] not in engines: engines.append(r["engine"])
    for e in engines:
        print(f"\n### {e}\n")
        print("| maxSeg s | minPause s | cap-cut window | WER % | fmt err % | join fmt err % | mid-word cuts | number splits "
              "| voice: word→text mean / p95 s | say: word→text mean / p95 s | chunks/min (voice) |")
        print("|---|---|---|---|---|---|---|---|---|---|---|")
        for r in sorted((r for r in rows if r["engine"] == e), key=lambda r: (-r["maxseg"], -r["minpause"], r["cutwin"] or 0)):
            raw = [l for l in open(os.path.join(out, f'raw_{e}_{r["maxseg"]}_{r["minpause"]}_{r["cutwin"]}.jsonl')) if l.strip()]
            v = h.score(out, sessions, audio, [l for l in raw if json.loads(l)["file"].startswith("voice")], r["maxseg"], r["minpause"])
            s = h.score(out, sessions, audio, [l for l in raw if json.loads(l)["file"].startswith("say")], r["maxseg"], r["minpause"])
            cw = f'last {r["cutwin"]} s' if r["cutwin"] else "2nd half (today)"
            print(f'| {r["maxseg"]} | {r["minpause"]} | {cw} | {r["wer"]} | {r["fmt"]} | {r["join_fmt"]} | {r["midcut"]} | '
                  f'{r["numsplit"]} | {v["lat_word"]} / {v["lat_word_p95"]} | {s["lat_word"]} / {s["lat_word_p95"]} | {v["cpm"]} |')
        # Live preview: re-transcribe the growing chunk every PREVIEW_STEP s.
        base = next((r for r in rows if r["engine"] == e and r["maxseg"] == 10 and r["minpause"] == 1.0 and not r["cutwin"]), None)
        if base:
            raw = [json.loads(l) for l in open(os.path.join(out, f'raw_{e}_10_1.0_None.jsonl')) if l.strip()]
            tsec = asec = prev_sum = 0.0
            for r in raw:
                prev = 0
                for cut, sec in zip(r["chunkCutSample"], r["chunkSeconds"]):
                    L = (cut - prev) / h.SR; prev = cut; tsec += sec; asec += L
                    n = int(L // PREVIEW_STEP)
                    prev_sum += sum(k * PREVIEW_STEP for k in range(1, n + 1))  # audio re-transcribed
            rtf = tsec / max(asec, 1e-9)
            print(f"\nLive preview ({e}, today's chunking): transcription runs at {rtf:.3f} s per audio second "
                  f"({1/rtf:.0f}x realtime). A provisional pass every {PREVIEW_STEP} s re-transcribes "
                  f"{prev_sum/asec:.1f}x the audio, about {prev_sum*rtf/asec*100:.0f}% of one core-equivalent "
                  f"of the engine while speaking (commit pass excluded).")

if __name__ == "__main__":
    main()
