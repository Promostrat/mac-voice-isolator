#!/usr/bin/env bash
# Builds the virtual microphone driver and the menu bar app into ./build.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"

command -v swift >/dev/null || { echo "Swift not found. Install Xcode or run: xcode-select --install"; exit 1; }
command -v clang++ >/dev/null || { echo "clang++ not found. Run: xcode-select --install"; exit 1; }
[[ "$(uname -m)" == "arm64" ]] || echo "Warning: this build targets Apple Silicon (arm64)."

"$ROOT/scripts/fetch-deps.sh"

echo "==> Building driver"
"$ROOT/scripts/build-driver.sh"

echo "==> Building app"
(cd App && swift build -c release --arch arm64)
BIN="$(cd App && swift build -c release --arch arm64 --show-bin-path)/VoiceIsolator"

APP="build/Mac Voice Isolator.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Models"
cp "$BIN" "$APP/Contents/MacOS/VoiceIsolator"
cp App/Resources/Info.plist "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $(tr -d '[:space:]' < VERSION)" "$APP/Contents/Info.plist"
cp -R App/Vendor/models/ "$APP/Contents/Resources/Models/"
# The voice gates need these two small models; fail loudly rather than ship without them.
for m in silero_vad.onnx speaker.onnx; do
  [[ -f "$APP/Contents/Resources/Models/$m" ]] || { echo "Missing bundled model $m (run scripts/fetch-deps.sh)"; exit 1; }
done
[[ -f App/Resources/AppIcon.icns ]] && cp App/Resources/AppIcon.icns "$APP/Contents/Resources/"

# Signing identity: ad-hoc by default (as upstream). Put a certificate's SHA-1
# in the git-ignored file .signing-identity (or CODESIGN_IDENTITY) to sign with
# it instead; macOS then keeps the microphone permission across rebuilds.
IDENTITY="${CODESIGN_IDENTITY:-$( [[ -f .signing-identity ]] && tr -d '[:space:]' < .signing-identity || echo - )}"
codesign --force --sign "$IDENTITY" --timestamp=none "$APP"

echo
echo "Built:"
echo "  build/driver/VoiceIsolator.driver"
echo "  $APP"
echo "Next: scripts/install.sh"
