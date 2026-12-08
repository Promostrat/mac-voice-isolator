#!/usr/bin/env bash
# Installs the driver (needs your admin password once) and the app.
set -euo pipefail
cd "$(dirname "$0")/.."

DRIVER="build/driver/VoiceIsolator.driver"
APP="build/Mac Voice Isolator.app"
if [[ ! -d "$DRIVER" || ! -d "$APP" ]]; then
  scripts/build.sh
fi

echo "==> Installing driver to /Library/Audio/Plug-Ins/HAL (admin password needed)"
sudo rm -rf /Library/Audio/Plug-Ins/HAL/VoiceIsolator.driver
sudo cp -R "$DRIVER" /Library/Audio/Plug-Ins/HAL/
sudo chown -R root:wheel /Library/Audio/Plug-Ins/HAL/VoiceIsolator.driver
echo "==> Restarting the audio system (sound drops out for a second)"
sudo killall coreaudiod || true
sleep 2

echo "==> Installing app to /Applications"
osascript -e 'quit app "Mac Voice Isolator"' >/dev/null 2>&1 || true
osascript -e 'quit app "Voice Isolator"' >/dev/null 2>&1 || true
rm -rf "/Applications/Voice Isolator.app"   # name used before v1.0
rm -rf "/Applications/Mac Voice Isolator.app"
cp -R "$APP" /Applications/
open "/Applications/Mac Voice Isolator.app"

echo
echo "Done. Look for the waveform icon in the menu bar,"
echo "then choose \"Voice Isolator Microphone\" as the mic in your call app."
