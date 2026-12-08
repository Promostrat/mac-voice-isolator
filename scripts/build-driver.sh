#!/usr/bin/env bash
# Builds build/driver/VoiceIsolator.driver with Xcode's clang (no CMake needed).
set -euo pipefail
cd "$(dirname "$0")/.."

ASPL="Vendor/libASPL"
OUT="build/driver/VoiceIsolator.driver"
OBJ="build/driver/obj"
[[ -f "$ASPL/include/aspl/Driver.hpp" ]] || { echo "libASPL missing. Run scripts/fetch-deps.sh"; exit 1; }

rm -rf "$OUT" "$OBJ"
mkdir -p "$OUT/Contents/MacOS" "$OBJ"

CXXFLAGS=(-std=c++17 -O2 -arch arm64 -mmacosx-version-min=13.0 -fPIC
          -Wno-invalid-offsetof -Wno-unused-parameter
          -I "$ASPL/include" -I "$ASPL/src")

# Compile libASPL and the driver in parallel.
pids=()
for src in "$ASPL"/src/*.cpp Driver/Driver.cpp; do
  name="$(basename "${src%.cpp}")"
  [[ "$src" == Driver/* ]] && name="VoiceIsolatorDriver"
  clang++ "${CXXFLAGS[@]}" -c "$src" -o "$OBJ/$name.o" &
  pids+=($!)
done
for p in "${pids[@]}"; do wait "$p"; done

clang++ -arch arm64 -mmacosx-version-min=13.0 -bundle \
  -o "$OUT/Contents/MacOS/VoiceIsolator" "$OBJ"/*.o \
  -framework CoreFoundation

sed -e 's/${MACOSX_BUNDLE_EXECUTABLE_NAME}/VoiceIsolator/' \
    -e 's/${MACOSX_BUNDLE_GUI_IDENTIFIER}/agency.prompt-digital.VoiceIsolator.Driver/' \
    -e 's/${MACOSX_BUNDLE_BUNDLE_NAME}/VoiceIsolator/' \
    -e 's/${MACOSX_BUNDLE_SHORT_VERSION_STRING}/1.1.0/g' \
    -e 's/${MACOSX_BUNDLE_COPYRIGHT}/Copyright (c) Prompt Digital/' \
    Driver/Info.plist.in > "$OUT/Contents/Info.plist"
grep -q '\${' "$OUT/Contents/Info.plist" && { echo "Info.plist has unfilled values"; exit 1; }

codesign --force --sign - --timestamp=none "$OUT"
echo "Built $OUT"
