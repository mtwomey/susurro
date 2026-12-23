#!/bin/bash
# BEA-914 live repro: naive (old 2 ms pacing) vs paced (fix) into a scratch field.
# Usage: scripts/caret-harness/run.sh textedit|ardia|zen|slack [runs=5]
# Hands off keyboard/mouse while it runs; it aborts if the front app changes.
set -u
cd "$(dirname "$0")"
H=./harness
if [ ! -x "$H" ]; then
  sed 's/@MainActor //; s/^ *@MainActor$//' ../../Sources/SusurroCore/PieceTyper.swift > /tmp/bea914-PieceTyper.swift
  swiftc -O -swift-version 5 /tmp/bea914-PieceTyper.swift ../../Sources/SusurroCore/AXFieldText.swift main.swift -o "$H" || exit 1
fi
APP=$1; RUNS=${2:-5}
case $APP in
  textedit) B=com.apple.TextEdit ;;
  ardia) B=com.ardia.browser ;;
  zen) B=app.zen-browser.zen ;;
  slack) B=com.tinyspeck.slackmacgap ;;
  *) echo "app?"; exit 1 ;;
esac
prep() {
  case $APP in
    textedit) osascript -e 'tell application "TextEdit" to activate' -e 'tell application "TextEdit" to make new document' >/dev/null ;;
    ardia|zen) open -b "$B" "file://$PWD/scratch.html"; sleep 2 ;;
    slack) echo "Focus an EMPTY message box in your own Slack DM (Return is never pressed), then press Enter here"; read -r ;;
  esac
  sleep 1.5
}
front() { osascript -e 'tell application "System Events" to get bundle identifier of first process whose frontmost is true'; }
cleanup() {
  # Never send close keys to anything but the app under test.
  [ "$(front)" = "$B" ] || { echo "cleanup skipped: front app is $(front)"; return; }
  case $APP in
    textedit) osascript -e 'tell application "TextEdit" to close front document saving no' >/dev/null ;;
    ardia|zen) osascript -e 'tell application "System Events" to keystroke "w" using command down' ;;
    slack) osascript -e 'tell application "System Events" to keystroke "a" using command down' -e 'tell application "System Events" to key code 51' ;;
  esac
}
for i in $(seq 1 "$RUNS"); do
  for m in naive paced; do prep; "$H" $m "$B" 12; cleanup; sleep 0.5; done
done | tee "/tmp/bea914-$APP-$(date +%H%M%S).log"
