<p align="center">
  <img src="docs/icon.png" width="128" height="128" alt="Mac Voice Isolator icon">
</p>

<h1 align="center">Mac Voice Isolator</h1>

<p align="center">
  <a href="https://github.com/ilirhushi/mac-voice-isolator/actions/workflows/build.yml"><img src="https://github.com/ilirhushi/mac-voice-isolator/actions/workflows/build.yml/badge.svg" alt="Build"></a>
  <a href="https://github.com/ilirhushi/mac-voice-isolator/releases/latest"><img src="https://img.shields.io/github/v/release/ilirhushi/mac-voice-isolator?label=download" alt="Latest release"></a>
  <img src="https://img.shields.io/badge/macOS-13%2B%20%C2%B7%20Apple%20Silicon-black?logo=apple" alt="macOS 13+, Apple Silicon">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue" alt="MIT license"></a>
  <a href="https://www.buymeacoffee.com/ilirhushi"><img src="https://img.shields.io/badge/Buy%20me%20a%20coffee-support-FFDD00?logo=buymeacoffee&logoColor=black" alt="Buy me a coffee"></a>
</p>

<!-- Screenshot: save a capture of the menu bar panel as docs/screenshot.png, then uncomment:
<p align="center"><img src="docs/screenshot.png" width="360" alt="Mac Voice Isolator menu bar panel"></p>
-->

A local, offline Krisp-style voice filter for macOS (Apple Silicon). It adds a
virtual microphone called **Voice Isolator Microphone**. Pick it in Zoom, Google
Meet, Teams, Discord, OBS or any other app, and they hear only your voice:

- **Remove background noise**: keyboard, fans, traffic, dogs, music (DPDFNet, full 48 kHz band).
- **Only my voice**: mutes other people talking near you (VoxLock target-speaker isolation,
  trained on a 12 second sample of your voice).

Everything runs on your Mac. No account, no subscription, no network access at runtime.

## How it works

```
 your real mic ──► Mac Voice Isolator.app ──► Voice Isolator Microphone ──► Zoom / Meet / ...
                   (menu bar)               (virtual audio driver)
                   1. DPDFNet: noise out
                   2. VoxLock: other voices out
```

| Part | What it is |
|---|---|
| `Driver/` | CoreAudio Audio Server Plug-In (C++, [libASPL](https://github.com/gavv/libASPL)). A loopback device: the app plays into its output side, call apps record from its input side. |
| `App/` | SwiftUI menu bar app. Two AUHAL units move audio through lock-free rings (`CAudioIO`, plain C so the realtime threads never touch Swift's allocator); a processing thread runs the models through the [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) C API with a statically linked ONNX Runtime. |
| Models | `dpdfnet2_48khz_hr.onnx` (10 MB) for noise, VoxLock int8 (`enroll.onnx` + `chunk_int8.onnx`, 79 MB) for voice isolation. Bundled inside the app. |

Added latency is about the processing chunk (40 ms by default) plus about 25 ms of model
look-ahead and a small safety buffer, so around 80 to 100 ms in total.

## Install

**Download:** grab the latest zip from [Releases](https://github.com/ilirhushi/mac-voice-isolator/releases/latest),
unzip it, and run `./install.sh` in Terminal from that folder. It asks for your password once
to install the virtual microphone driver.

The app is free and open source but not notarized by Apple, so the script clears macOS's
download quarantine flag for it. If you prefer, build it yourself instead:

## Build from source

Requirements: macOS 13+, Apple Silicon, Xcode 15+ (or its Command Line Tools with Swift 5.9+). Nothing else to install.

```bash
scripts/build.sh     # downloads dependencies once, builds driver + app into ./build
scripts/install.sh   # installs the driver (asks for your password) and the app
```

Then:

1. Click the menu bar icon. Allow microphone access when macOS asks.
2. Click **Train my voice...** and read the text for 12 seconds in a quiet room.
3. In your call app, choose **Voice Isolator Microphone** as the microphone.

To remove everything: `scripts/uninstall.sh`.

## Settings

- **Microphone**: which real mic to clean up (default follows the system input, and never the virtual mic itself).
- **Latency**: 20 ms (snappiest, more CPU), 40 ms (default), 80 ms (lightest).
- **Output gain**: boost or cut the cleaned signal.
- **Launch at login**.

The power switch at the top turns processing off; the virtual mic then passes your real mic through unchanged, so call apps keep working.

In this fork (1.3.0+) Voice Isolator Microphone only exists while the app is running: quit it (or if it crashes) and the mic disappears within a few seconds, so apps fall back to their next microphone instead of recording silence.

## Limits

- "Only my voice" works at 16 kHz (the VoxLock model's rate), which is the same as most call apps send. Noise removal alone keeps the full 48 kHz band.
- If you and someone else talk at exactly the same time, some of their voice can leak through.
- The driver and app are ad-hoc signed for your own Mac. To share the app with others you would need an Apple Developer ID and notarization.

## Releasing (maintainers)

Push a version tag and GitHub Actions builds and publishes the release zip:

```bash
git tag v1.0.0 && git push origin v1.0.0
```

## Contributing

Bug reports and pull requests are welcome. Please use the issue templates, and include
your macOS version, Mac model and microphone for audio problems.

## Support

Mac Voice Isolator is free and open source. If it saves you a Krisp subscription and you'd like
to say thanks, you can [buy me a coffee](https://www.buymeacoffee.com/ilirhushi).

## License

MIT, see [LICENSE](LICENSE). Third-party libraries and models (libASPL, sherpa-onnx,
ONNX Runtime, DPDFNet, VoxLock) are MIT or Apache-2.0; see
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
