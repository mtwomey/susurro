#!/usr/bin/python3 -I
"""Hands-free chunk-length / pause sweep (BEA-941). Measurement only.

Builds hands-free sessions offline and replays them through
`susurro-cli --handsfree` (same PauseSegmenter + HandsFreeJoin as the app):
  voice  - Matthew's clips v01..v15 stitched with gaps cycling 0.3/0.7/0.9/1.3 s
           (so some gaps are below / above each minPause)
  say    - long continuous `say` passages (no paragraph pauses), cap-cut heavy
Audio is written to <out-dir> only (never into the repo).

Grid: maxSegment x minPause x engine, plus the cap-cut-window variant
(quietest frame in the last 1.5 s instead of the segment's second half).

Per cell:
  wer        word error rate, case/punct-insensitive
  fmt        case/punctuation errors on correctly recognised words (per 100 words)
  join_fmt   same, restricted to the word either side of a chunk join
  midcut     forced cuts whose cut frame is louder than the speech threshold
             (cut inside a word) / forced cuts
  numsplit   chunk joins with a digit on both sides
  lat_end    mean / p95 s from a chunk's last speech to its text being inserted
             (pause cut: lastSpeech+minPause; forced cut: chunkStart+maxSegment;
              + transcription time + joint-clip time)
  lat_word   mean s from a word being spoken to insertion (lat_end + half the
             chunk's speech span, words assumed uniform)
  cpm        inserted chunks per minute of audio

usage: handsfree_latency_sweep.py <voice-dir> <out-dir> <susurro-cli> [--engines a,b] [--quick]
"""
import array, json, math, os, re, subprocess, sys, time, wave

SR = 16000
MAXSEG = [4, 6, 8, 10]
MINPAUSE = [0.6, 0.8, 1.0]
GAPS = [0.3, 0.7, 0.9, 1.3]
SAY = [
    ("say1", "So the plan for this quarter is pretty simple we want to ship the new onboarding flow by the end of "
     "March and then spend April measuring how many people actually finish it the last version lost about forty two "
     "percent of new users on the second screen which is where we asked for a credit card before showing anything "
     "useful the new flow moves that to the very end and adds a short tour so people can see what they are paying "
     "for before they pay we also need to decide whether the free tier stays at three projects or goes up to five "
     "because support keeps telling us that three is the number people complain about most"),
    ("say2", "Please send the invoice to the accounts payable team at extension 4471 and copy Sarah on it the "
     "amount should be twelve thousand three hundred and fifty dollars which covers the November work plus the two "
     "extra days in early December when the server migration ran long we agreed on net thirty terms so payment "
     "should land around January 15th if anything in the purchase order number 88213 does not match please call "
     "me before you submit it rather than after because fixing a rejected invoice usually takes another two weeks "
     "and nobody wants that right before the holidays"),
    ("say3", "Okay here is what happened on the call the customer says the dashboard has been slow since Tuesday "
     "mostly in the afternoon when their whole team logs in at once they tried clearing the cache and switching "
     "browsers and neither helped I asked them to send a screenshot of the network tab and they said they would do "
     "that tomorrow morning my guess is it is the new reporting query that runs on every page load we should check "
     "whether it can be cached for a few minutes or moved to a background job and then follow up with them by "
     "Thursday at the latest"),
]

def sh(cmd, **kw): return subprocess.run(cmd, check=True, **kw)

def read(path):
    with wave.open(path) as w:
        assert w.getframerate() == SR and w.getnchannels() == 1, path
        a = array.array("h"); a.frombytes(w.readframes(w.getnframes())); return list(a)

def write(path, s):
    with wave.open(path, "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(SR)
        w.writeframes(array.array("h", s).tobytes())

def to16k(src, dst): sh(["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", src, dst])

def trim(s, thr=300):
    win = 320; idx = [i for i in range(0, len(s) - win, win) if max(abs(x) for x in s[i:i + win]) > thr]
    if not idx: return s
    return s[max(0, idx[0] - 1600): min(len(s), idx[-1] + win + 1600)]

def build_corpus(voice_dir, out):
    os.makedirs(out, exist_ok=True)
    refs = {}
    for line in open(os.path.join(voice_dir, "references.tsv")):
        if line.startswith("#") or "\t" not in line: continue
        k, v = line.rstrip("\n").split("\t", 1); refs[k] = v
    sessions = {}
    clips = sorted(k for k in refs if os.path.exists(os.path.join(voice_dir, k)))
    if clips:
        # Two voice sessions so each gap value lands on different clip pairs.
        for n, order in enumerate([clips, clips[::-1]]):
            samples, text = [], []
            for i, c in enumerate(order):
                tmp = os.path.join(out, "_tmp.wav"); to16k(os.path.join(voice_dir, c), tmp)
                samples += trim(read(tmp)); text.append(refs[c])
                if i < len(order) - 1: samples += [0] * int(GAPS[(i + n) % len(GAPS)] * SR)
            name = f"voice{n + 1}.wav"; write(os.path.join(out, name), samples); sessions[name] = " ".join(text)
    for name, text in SAY:
        aiff = os.path.join(out, name + ".aiff"); sh(["say", "-r", "185", "-o", aiff, text])
        to16k(aiff, os.path.join(out, name + ".wav")); os.remove(aiff)
        sessions[name + ".wav"] = text
    json.dump(sessions, open(os.path.join(out, "references.json"), "w"), indent=1)
    return sessions

def norm(w): return re.sub(r"[^\w']", "", w.lower())

NUMS = {"zero":"0","one":"1","two":"2","three":"3","four":"4","five":"5","six":"6","seven":"7","eight":"8","nine":"9"}
def words(t):
    t = t.replace("%", " percent").replace("$", "")
    return [w for w in t.split() if norm(w)]

def align(ref, hyp):
    """Levenshtein on normalised words; returns (edits, pairs[(ri,hi)])."""
    R, H = [norm(w) for w in ref], [norm(w) for w in hyp]
    n, m = len(R), len(H)
    d = [[0] * (m + 1) for _ in range(n + 1)]
    for i in range(n + 1): d[i][0] = i
    for j in range(m + 1): d[0][j] = j
    for i in range(1, n + 1):
        for j in range(1, m + 1):
            d[i][j] = min(d[i-1][j] + 1, d[i][j-1] + 1, d[i-1][j-1] + (R[i-1] != H[j-1]))
    pairs, i, j = [], n, m
    while i > 0 and j > 0:
        if d[i][j] == d[i-1][j-1] + (R[i-1] != H[j-1]):
            if R[i-1] == H[j-1]: pairs.append((i - 1, j - 1))
            i, j = i - 1, j - 1
        elif d[i][j] == d[i-1][j] + 1: i -= 1
        else: j -= 1
    return d[n][m], pairs[::-1]

def surface(w):  # case of first letter + trailing punctuation
    m = re.search(r"[A-Za-z0-9]", w); first = w[m.start()] if m else ""
    return (first.isupper(), re.search(r"[^\w']*$", w).group(0))

def frame_rms(s, i, win=320):
    seg = s[max(0, i - win // 2): i + win // 2] or [0]
    return math.sqrt(sum(x * x for x in seg) / len(seg)) / 32768

def floor_rms(s):
    win = 320; lv = sorted(math.sqrt(sum(x * x for x in s[i:i+win]) / win) / 32768 for i in range(0, len(s) - win, win * 5))
    return lv[len(lv) // 10] if lv else 0

def score(out, sessions, audio, cell_json, maxseg, minpause):
    tot = dict(ref=0, edits=0, matched=0, fmt=0, join_words=0, join_fmt=0, forced=0, midcut=0, joins=0,
               numsplit=0, chunks=0, secs=0.0, lat_end=[], lat_word=[])
    for line in cell_json:
        r = json.loads(line); f = r["file"]; ref = words(sessions[f]); hyp = words(r["typed"])
        s = audio[f]; tot["secs"] += len(s) / SR
        edits, pairs = align(ref, hyp)
        tot["ref"] += len(ref); tot["edits"] += edits; tot["matched"] += len(pairs)
        # chunk boundaries in hyp word index space
        bounds, acc = set(), 0
        for c in r["chunks"][:-1]:
            acc += len(words(c)); bounds.update({acc - 1, acc})
        for ri, hi in pairs:
            bad = surface(ref[ri]) != surface(hyp[hi])
            tot["fmt"] += bad
            if hi in bounds: tot["join_words"] += 1; tot["join_fmt"] += bad
        ch = r["chunks"]; tot["chunks"] += len(ch); tot["joins"] += max(0, len(ch) - 1)
        for a, b in zip(ch, ch[1:]):
            if re.search(r"\d\W*$", a) and re.match(r"\W*\d", b): tot["numsplit"] += 1
        fl = floor_rms(s); thr = max(0.004, fl * 3)
        prev = 0; js = r.get("jointSeconds", 0) / max(1, len(ch))
        for cut, last, sec, forced in zip(r["chunkCutSample"], r["chunkLastSpeech"], r["chunkSeconds"], r["chunkForced"]):
            if forced:
                tot["forced"] += 1; tot["midcut"] += frame_rms(s, cut) > thr
                detect = min(len(s), prev + maxseg * SR)
            else:
                detect = min(len(s), last + minpause * SR) if cut < len(s) else len(s)
            le = (detect - last) / SR + sec + js
            tot["lat_end"].append(le); tot["lat_word"].append(le + max(0, last - prev) / SR / 2)
            prev = cut
    def p95(x): x = sorted(x); return x[min(len(x) - 1, int(0.95 * len(x)))] if x else 0
    return dict(wer=round(100 * tot["edits"] / max(1, tot["ref"]), 2),
                fmt=round(100 * tot["fmt"] / max(1, tot["matched"]), 2),
                join_fmt=round(100 * tot["join_fmt"] / max(1, tot["join_words"]), 1),
                midcut=f'{tot["midcut"]}/{tot["forced"]}', numsplit=tot["numsplit"],
                lat_end=round(sum(tot["lat_end"]) / max(1, len(tot["lat_end"])), 2), lat_end_p95=round(p95(tot["lat_end"]), 2),
                lat_word=round(sum(tot["lat_word"]) / max(1, len(tot["lat_word"])), 2), lat_word_p95=round(p95(tot["lat_word"]), 2),
                cpm=round(60 * tot["chunks"] / max(1, tot["secs"]), 1), chunks=tot["chunks"])

def main():
    voice, out, cli = sys.argv[1:4]
    engines = ["parakeet", "cohere", "whisper"]
    if "--engines" in sys.argv: engines = sys.argv[sys.argv.index("--engines") + 1].split(",")
    corpus = os.path.join(out, "corpus")
    sessions = (json.load(open(os.path.join(corpus, "references.json"))) if os.path.exists(os.path.join(corpus, "references.json"))
                else build_corpus(voice, corpus))
    files = [os.path.join(corpus, f) for f in sessions]
    audio = {f: read(os.path.join(corpus, f)) for f in sessions}
    cells = [(e, ms, mp, None) for e in engines for ms in MAXSEG for mp in MINPAUSE]
    cells += [(e, ms, 1.0, 1.5) for e in engines for ms in MAXSEG]
    if "--quick" in sys.argv: cells = cells[:2]
    res_path = os.path.join(out, "results.jsonl")
    done = set()
    if os.path.exists(res_path):
        for l in open(res_path): d = json.loads(l); done.add((d["engine"], d["maxseg"], d["minpause"], d["cutwin"]))
    for e, ms, mp, cw in cells:
        if (e, ms, mp, cw) in done: continue
        cmd = [cli, "--engine", e, "--handsfree", "--max-segment", str(ms), "--min-pause", str(mp)]
        if cw: cmd += ["--cap-cut-window", str(cw)]
        t0 = time.time()
        p = subprocess.run(cmd + files, capture_output=True, text=True)
        # CoreML (E5RT) can print a warning to stdout with no newline, glued to the
        # front of the first JSON line: take each line from its first '{"'.
        raw = [l[l.index('{"'):] for l in p.stdout.splitlines() if '{"' in l]
        # whisper.cpp's ggml-metal device teardown aborts in exit() (rc 134) after
        # all output is written; accept a cell only when every file produced its line.
        if len(raw) != len(files):
            print("FAIL", e, ms, mp, cw, p.returncode, p.stderr[-500:], flush=True); continue
        with open(os.path.join(out, f"raw_{e}_{ms}_{mp}_{cw}.jsonl"), "w") as fh: fh.write("\n".join(raw) + "\n")
        row = dict(engine=e, maxseg=ms, minpause=mp, cutwin=cw, wall=round(time.time() - t0, 1),
                   **score(out, sessions, audio, raw, ms, mp))
        with open(res_path, "a") as fh: fh.write(json.dumps(row) + "\n")
        print(json.dumps(row), flush=True)
    print("DONE", flush=True)

if __name__ == "__main__":
    main()
