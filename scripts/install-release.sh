#!/usr/bin/env bash
# Installs a downloaded release (prebuilt app + driver in this folder).
set -euo pipefail
cd "$(dirname "$0")"

APP="Mac Voice Isolator.app"
DRIVER="VoiceIsolator.driver"
[[ -d "$APP" && -d "$DRIVER" ]] || { echo "Run this from the unzipped release folder."; exit 1; }
[[ "$(uname -m)" == "arm64" ]] || { echo "This build is for Apple Silicon Macs."; exit 1; }

# Downloaded files are quarantined; these are ad-hoc signed, not notarized.
xattr -dr com.apple.quarantine "$APP" "$DRIVER" 2>/dev/null || true

echo "==> Installing driver to /Library/Audio/Plug-Ins/HAL (admin password needed)"
sudo rm -rf "/Library/Audio/Plug-Ins/HAL/$DRIVER"
sudo cp -R "$DRIVER" /Library/Audio/Plug-Ins/HAL/
sudo chown -R root:wheel "/Library/Audio/Plug-Ins/HAL/$DRIVER"
echo "==> Restarting the audio system (sound drops out for a second)"
sudo killall coreaudiod || true
sleep 2

echo "==> Installing app to /Applications"
osascript -e 'quit app "Mac Voice Isolator"' >/dev/null 2>&1 || true
osascript -e 'quit app "Voice Isolator"' >/dev/null 2>&1 || true
rm -rf "/Applications/Voice Isolator.app"   # name used before v1.0
rm -rf "/Applications/$APP"
cp -R "$APP" /Applications/
open "/Applications/$APP"

echo
echo "Done. Click the waveform icon in the menu bar, train your voice,"
echo "then pick \"Voice Isolator Microphone\" as the mic in your call app."
