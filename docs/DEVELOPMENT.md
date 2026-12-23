# Susurro — Development Guide

Everything needed to resume development on a fresh machine (or with a fresh
AI assistant). Read `ARCHITECTURE.md` first for the code map and constraints.

## Setting up a development machine

Prerequisites: Apple Silicon Mac, macOS 15+ (26+ to work on AI Cleanup),
Xcode (full install, not just CLT — needed for the macOS SDK), cmake
(`brew install cmake`), gh CLI for releases (`brew install gh`).

```bash
git clone --recurse-submodules https://github.com/mtwomey/susurro
cd susurro
make whisper     # builds vendored whisper.cpp static libs (~1 min, once)
make test        # golden + unit tests should pass before you change anything
make run         # build, bundle, launch
```

### Signing identity (important — do this before iterating)

macOS ties Accessibility/mic permission grants to the app's code signature.
Ad-hoc signatures (`codesign -s -`) change on every rebuild, which resets the
grants and makes iteration miserable. Create a stable self-signed identity
named **Susurro Dev** (the Makefile's `SIGN_ID`):

```bash
cat > /tmp/cert.conf <<'EOF'
[ req ]
distinguished_name = dn
x509_extensions = ext
prompt = no
[ dn ]
CN = Susurro Dev
[ ext ]
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
basicConstraints = critical,CA:false
EOF
openssl req -x509 -newkey rsa:2048 -keyout /tmp/s.key -out /tmp/s.crt -days 3650 -nodes -config /tmp/cert.conf
# NOTE: -legacy is required with OpenSSL 3.x or the keychain import fails
openssl pkcs12 -export -legacy -inkey /tmp/s.key -in /tmp/s.crt -out /tmp/s.p12 -passout pass:susurro -name "Susurro Dev"
security import /tmp/s.p12 -k ~/Library/Keychains/login.keychain-db -P susurro -T /usr/bin/codesign
security add-trusted-cert -p codeSign -k ~/Library/Keychains/login.keychain-db /tmp/s.crt
security find-identity -v -p codesigning   # should list "Susurro Dev"
```

If you skip this, edit `SIGN_ID` in the Makefile to `-` (ad-hoc) and expect
permission re-grants after rebuilds.

## Make targets

| Target | What |
|---|---|
| `make whisper` | cmake-build vendored whisper.cpp → `build-whisper/` (rerun after submodule bumps) |
| `make app` | swift build + assemble `build/Susurro.app` + sign |
| `make run` | `make app` + relaunch |
| `make test` | swift test (goldens, filters, rules config) |
| `make install` | deploy to `/Applications` + relaunch from there |
| `make dist` | zip for distribution (version from Info.plist) |
| `make clean` | remove `.build/` and `build/` |

## Legacy model seeding (dev machines only)

If you have a local `whisper.cpp` checkout with its own `models/ggml-small.en.bin`
(from following the whisper.cpp build instructions directly, independent of this
repo's `vendor/whisper.cpp` submodule), Susurro can adopt that file by local copy
on launch instead of re-downloading the 466 MB model from Hugging Face.

This is gated behind the `SUSURRO_DEV_SEED_LEGACY_MODEL=1` environment variable
(`ModelManager.seedFromLegacyIfNeeded`, checked against a local
`whisper.cpp/models/ggml-small.en.bin` checkout) so it never fires in a
production build or launch — Homebrew installs, distributed zips, and
`make install`/`make dist` builds should never reach outside their own
sandboxed Application Support data. It's also why `brew uninstall --zap`
looked like it wasn't removing models on a dev machine: zap deleted them fine,
but relaunching the (old, ungated) build silently reseeded from the legacy
checkout.

`make run` sets this automatically via `open --env`. If you launch the binary
directly for debugging (see below), export it yourself:

```bash
SUSURRO_DEV_SEED_LEGACY_MODEL=1 ./build/Susurro.app/Contents/MacOS/Susurro
```

## Testing

- **Unit/golden tests** (`make test`): PostProcessor goldens are pinned to the
  output of the retired Python implementation (a local ptt checkout,
  `nemo_itn_daemon.py:apply_verbal_punctuation`) with two documented
  divergences (newline works, single backslash). Don't "fix" goldens casually.
- **Corpus regression**: `.build/release/susurro-cli <model.bin> Fixtures/*.wav` (or `--engine parakeet`; `scripts/ab_engines.py` for the engine A/B)
  — expected transcripts live in the golden tests / git history. When a
  real-world mishear matters, record a clip into `Fixtures/` and note the
  expected text.
- **Manual acceptance**: `CHECKLIST.md`, run before each release. The
  "fresh user account install" line is the one that catches packaging bugs
  (0.1.0 shipped broken because it was skipped).

## The "While Dictating" menu

Two independent checkboxes, both off by default. `WhileDictatingMenu` holds the
menu's state and speaker search; `StatusMenuController` only draws it. Timing
of both features is shared in `QuietWhileRecording`. Unticking a box while
recording still restores what was muted or paused.

| Defaults key | Meaning |
|---|---|
| `muteMacWhileDictating` (bool) | Mute This Mac |
| `pauseSonosWhileDictating` (bool) | Pause Sonos. Unset: on if a room is set |
| `pauseSonosRoom` (string) | The room. Kept when Pause Sonos is unticked |

Settings made with the Terminal commands of the test versions show up as
ticked. The commands still work, from the next recording:

```bash
defaults write com.mtwomey.susurro muteMacWhileDictating -bool true
defaults write com.mtwomey.susurro pauseSonosRoom "Office"
defaults write com.mtwomey.susurro pauseSonosWhileDictating -bool true  # only needed if the box was unticked before
```

### Pause Sonos

- While off: no discovery, no network request, no Local Network prompt. While
  on, speakers are searched for at launch, when the box is ticked, on Look
  Again, when the submenu opens (unless rooms were found in the last 30 s) and
  when a recording starts. Nothing polls while idle.
- One room found: picked automatically. Several: nothing pauses until the user
  picks one.
- The room's whole group pauses when recording starts (push-to-talk, hands-free
  or latch) and resumes about 1 s after it ends, only if Susurro paused it.
  Code: `SonosPauser`, `SonosClient`.
- Local network access: macOS has no way to ask whether it was granted. A
  refused search should report `PolicyDenied`, but so should one whose prompt
  is still open (not reproduced here), and a refusal can also look like an empty result. So the menu
  shows "not found" plus "Check Local Network Access…" in every such case.
  After ticking, it keeps trying for up to 60 s while the search is refused, so
  clicking Allow is enough.
- Log: `log stream --predicate 'subsystem == "com.mtwomey.susurro" AND category == "sonos"'`.
  Presses under 0.5 s are logged as `short press`.
- Known limit: a crash or `pkill` (which `make run` and `make install` use)
  while recording leaves the music paused. A normal quit resumes it.
- Test without real speakers: run `scripts/sonos_sim.py "Sim Room"` (add a port
  such as 14001 for a second room), then the app binary with
  `-DevSonosSimOnly YES -pauseSonosRoom "Sim Room" -pauseSonosWhileDictating YES`.
  `DevSonosSimOnly` ignores real speakers. Launch arguments change no defaults,
  but clicks in the menu do, and an installed copy shares them.

### Mute This Mac

- While off, no audio device is touched (except to undo a mute left by a crash).
- Mutes the default output when recording starts and unmutes it about 1 s after
  it ends. The volume level is not touched, except on outputs without a mute
  control: those go to volume 0 and back. Outputs with neither are left alone.
  Code: `MacMuter`, `SystemOutputDevices`; timing in `QuietWhileRecording`.
- Already muted: stays muted. Unmuted by the user while recording: stays unmuted.
- Output switched while recording: the old one is unmuted, the new one muted.
  An output that disappears while muted is unmuted when it returns.
- Before muting, the change is noted in the defaults (`muteMacRestore`). After a
  crash or `pkill` the Mac stays muted until Susurro is launched again, or the
  user unmutes it.
- Calls: nothing is muted while another process has microphone input running,
  and a call that starts mid-recording unmutes within about 0.5 s. Siri's
  always-on listener (`com.apple.CoreSpeech`) is ignored. Known limits: any
  other always-on microphone app prevents muting (the log names it), and a call
  app that closes the microphone while you are muted in the call is not seen,
  so the call would be silenced.
- Log: `log stream --predicate 'subsystem == "com.mtwomey.susurro" AND category == "macAudio"'`.

## Debugging

- Terminal launch shows live logs: `./build/Susurro.app/Contents/MacOS/Susurro`
  (all app logs use the `[susurro]` NSLog prefix; via `log show` the content is
  privacy-redacted, so prefer direct launch).
- Watch permission attribution: `log stream --predicate 'process == "tccd"'`.
- Control Center indicator decisions: subsystem `com.apple.cameracapture`
  in ControlCenter's log (see history/PLAN.md mic-pill investigation for the method).

## Cutting a release

1. Bump `CFBundleShortVersionString` and `CFBundleVersion` in `Support/Info.plist`
2. `make test` + run CHECKLIST.md (including a fresh-user-account install!)
3. Commit, push
4. `make dist`
5. `gh release create v0.x.y build/Susurro-0.x.y.zip --title "Susurro 0.x.y" --notes-file <notes.md>`
6. Release notes: lead with user-visible changes; include the install steps
   (unnotarized build = "Open Anyway" instructions); if a prior release is
   broken, edit its notes with a warning banner (`gh release edit`)

Distribution is currently self-signed (rung 1). Moving to Developer ID +
notarization (`notarytool`) removes the "Open Anyway" step — see the
"Packaging" discussion in history/PLAN.md / README.

## Where future work is parked

`history/PLAN.md` bottom: v2 parking lot (overlay text preview, history, per-app
formatting, custom PTT key capture flow, streaming AI cleanup, notarization)
and the mic-pill investigation record. The predecessor Python implementation
lives in a local ptt checkout (local only) for reference; it is retired
(`make install` there resurrects it if ever needed).
