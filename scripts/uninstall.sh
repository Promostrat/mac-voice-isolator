#!/usr/bin/env bash
# Removes the app, the driver and the saved voice sample.
set -euo pipefail
echo "Tip: turn off Launch at login in the app's Settings before uninstalling, or remove it"
echo "afterwards in System Settings > General > Login Items."
osascript -e 'quit app "Mac Voice Isolator"' >/dev/null 2>&1 || true
rm -rf "/Applications/Mac Voice Isolator.app" "/Applications/Voice Isolator.app"
rm -rf "$HOME/Library/Application Support/VoiceIsolator"
defaults delete agency.prompt-digital.VoiceIsolator >/dev/null 2>&1 || true
tccutil reset Microphone agency.prompt-digital.VoiceIsolator >/dev/null 2>&1 || true
sudo rm -rf /Library/Audio/Plug-Ins/HAL/VoiceIsolator.driver
sudo killall coreaudiod || true
echo "Mac Voice Isolator removed."
