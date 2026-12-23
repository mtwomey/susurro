# Susurro manual acceptance checklist

Run before each release (and during the dogfooding week). Automated coverage —
unit tests + fixture corpus — lives in `make test`; this list is what can't be
automated: real apps, real permissions, real hardware events.

## Core dictation

- [ ] Dictate into: Slack, a terminal, a browser text field, Notes
- [ ] Dictate into a full-screen app — overlay appears above it, focus unmoved
- [ ] Dictate into a password field — expect no typed text (secure input blocks
      synthetic keystrokes); transcript lands on the clipboard with a toast,
      even with the clipboard toggle off
- [ ] Clipboard toggle off (default): dictating leaves existing clipboard
      contents untouched; toggle on: transcript is copied
- [ ] Rapid dictations back-to-back — no overlap, no dropped transcripts
- [ ] Hands-free: hold PTT, tap latch key, release — overlay turns blue
      (HANDS-FREE); text typed at each pause; tap PTT stops and types the rest
- [ ] Hands-free: Esc discards untyped audio; Esc passes through when not latched
- [ ] Hands-free: 60 s silence → warning at 50 s, stop at 60 s; app switch stops
      and nothing lands in the other app
- [ ] Hands-free: PTT = Right Command → latch is Right Option; menu never offers
      the PTT key as latch key
- [ ] Hold key, say nothing, release — nothing typed (hallucination filter)
- [ ] Very long dictation (60s+) — transcript complete, memory returns to baseline

## Recording indicators

- [ ] Overlay shows/hides with the key; waveform tracks voice; timer counts
- [ ] System mic pill and orange dot appear during recording, vanish after

## Resilience

- [ ] Close laptop lid mid-idle, reopen — hotkey still works (event tap survives)
- [ ] Switch default mic (connect/disconnect AirPods) while idle — next dictation works
- [ ] Disconnect mic mid-recording — "Recording interrupted" toast, no crash
- [ ] Corrupt/delete active model file, relaunch — falls back or shows clear error
- [ ] Revoke Accessibility in System Settings — menu reflects it, re-grant recovers

## Settings

- [ ] Switch PTT key; dictate with new key; old key inert; survives relaunch
- [ ] Model switch mid-session; dictation uses new model (listen for accuracy change)
- [ ] Edit rules.json (add a substitution), dictate — applies without restart
- [ ] AI Cleanup on: long dictation cleaned; short dictation instant; off: raw
- [ ] Start at Login on → reboot → Susurro present and working
- [ ] Help… window opens, and its content matches the current menu items
- [ ] Fresh launch: menu briefly shows "Loading model…" (or "Downloading
      model…" on first run), then that item disappears once the model is
      ready — no lingering "Start Test Recording" item
- [ ] Revoke Microphone permission, relaunch: menu shows "Mic access denied
      — click to open Settings"; clicking opens System Settings
- [ ] Same, but with the active model already downloaded (fast load): the
      mic-denied message must still be showing a few seconds after launch —
      it must not get silently replaced/cleared once the model finishes
      loading (the model-status and mic-denied warning share one menu slot)
- [ ] About Susurro (bottom of menu, under its own divider) shows the
      correct installed version number

## Smart Spacing (opt-in, default off)

Self-tracked (Susurro remembers what *it* typed and where — no field read).
See history/SMART_SPACING_PLAN.md for why an earlier Accessibility-based design was
abandoned (it silently did nothing in Electron apps, browsers, and Terminal).

- [ ] Toggle on: dictate anything, then dictate again into the same field
      without switching apps — a space appears before the new text,
      regardless of what the first dictation ended with (letter, digit,
      comma, `.`, `!`, `?`, closing quote/paren — all the same now)
- [ ] Dictate something ending in a space you said explicitly (or that
      already ends in whitespace) — no doubled-up space
- [ ] Toggle off (default): no behavior change at all vs. today
- [ ] Works the same in TextEdit/Notes, in an Electron app (Slack, VS Code,
      or this app itself), in Terminal, and in a browser text field — this
      is the whole point of the self-tracking redesign; regressions here are
      the highest-priority thing to catch
- [ ] Dictate, then switch to a different app, then switch back and dictate
      again — no space (memory resets on app switch, as designed)
- [ ] Dictate, then manually type or delete characters by hand, then dictate
      again — Susurro won't notice the manual edit (documented limitation,
      not a bug); confirm this doesn't crash or misbehave, just doesn't
      account for the hand-typed change
- [ ] First dictation after launch (nothing typed yet this session) — no
      space, no crash
- [ ] Password field — unaffected; typing still blocked/copied as before,
      and the memory is cleared rather than recording secure-field content

## While Dictating (both off by default)

- [ ] Fresh settings: both boxes unticked, no Sonos Room line, no Local Network prompt
- [ ] Mute This Mac: sound stops while dictating, comes back about 1 s after; volume unchanged
- [ ] Already muted before dictating — still muted afterwards
- [ ] First tick of Pause Sonos: macOS asks for local network access; after Allow the rooms appear
- [ ] One room: picked by itself. Several: "Choose a Sonos room" until one is picked
- [ ] Music pauses and resumes in push-to-talk, hands-free and latch; paused music is not started
- [ ] Untick Pause Sonos, tick it again — same room
- [ ] Untick each box during a hands-free dictation — sound and music still come back
- [ ] Speaker unplugged, or Local Network off for Susurro: "… not found" and "Check Local
      Network Access…" (opens the right settings pane); dictation works as usual
- [ ] On a call (each call app you use): not muted while you are unmuted in the call. Then mute
      yourself in the call and dictate: note whether the call goes silent (known gap)

## Fresh-machine install (before sharing)

- [ ] New user account: install per README, reach working dictation without terminal
