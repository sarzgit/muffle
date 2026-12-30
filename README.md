# Muffle

[![CI](https://github.com/sarzgit/muffle/actions/workflows/ci.yml/badge.svg)](https://github.com/sarzgit/muffle/actions/workflows/ci.yml)
[![Latest release](https://img.shields.io/github/v/release/sarzgit/muffle)](https://github.com/sarzgit/muffle/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/sarzgit/muffle/total)](https://github.com/sarzgit/muffle/releases)
![macOS 14+](https://img.shields.io/badge/macOS-14%2B-blue)
[![License: MIT](https://img.shields.io/github/license/sarzgit/muffle)](LICENSE)

Control your Sony headphones from the Mac menu bar. On the WH-1000XM6, **Quick Listen** lets voices through for 10 seconds, then restores your previous noise mode. Save noise control, EQ and DSEE settings together as **Scenes**.

<img src="docs/panel.png" alt="Muffle’s WH-1000XM6 panel with Coding, Music and Walking Scenes, noise cancelling selected, and Quick Listen controls" width="398">

> **Status:** Verified on **WH-1000XM6** and **ULT WEAR (WH-ULT900N)**. See [supported models](#supported-models) or [help test another model](https://github.com/sarzgit/muffle/issues/new?template=model-support.yml).
>
> *Muffle is an independent open-source project and is not affiliated with or endorsed by Sony. "Sony", "Sound Connect", and model names are trademarks of their respective owners.*

## What it does

Crema opens by default. Use the sun or moon to switch between light and dark, or the gear for Settings. Drag the headphones to rotate them, hold Shift while dragging to roll, and double-click to reset. If the menu bar icon is hidden, open Muffle from Finder or Spotlight.

- **Status at a glance:** Battery level (including left, right, and case on earbuds), active Bluetooth codec, and firmware version.
- **Noise control:** Off, Noise Cancelling, and Ambient Sound (levels 1–20 plus Focus on Voice). On the WH-1000XM6, changing noise control from Muffle turns Auto Ambient Sound off and sets adaptive sensitivity to Standard.
- **Equalizer:** Switch headphone presets or drag the curve directly (10 bands on the WH-1000XM6; Clear Bass + 5 bands on the WH-1000XM5, WF-1000XM5 and ULT WEAR).
- **DSEE Extreme:** Toggle audio upscaling on the WH-1000XM6, WH-1000XM5 and WF-1000XM5.
- **Command-line tool:** Includes a `muffle` CLI for scripting and reading Speak-to-Chat status (read-only; see [Safety](#safety)).
- **Native and lightweight:** Lives in your menu bar with no Dock icon, optional Open at login, and automatic updates via [Sparkle](https://sparkle-project.org) (installed only when you approve).

Muffle does not switch Bluetooth codecs (macOS chooses the codec, so LDAC is not supported), update firmware, or show Now Playing.

### Scenes and listening tools

On a WH-1000XM6, choose **Coding**, **Music** or **Walking** to apply noise control and an EQ preset together. In **Settings > Scenes**, choose from six custom icons, pin up to three Scenes, and set noise control, EQ and DSEE individually. Unchanged settings stay as they are. A Scene can open a signed local Mac app once the headphones confirm the settings. A failed change can leave earlier settings applied. Check the panel before retrying.

- **Quick Listen** temporarily switches Ambient Sound to level 20 with Focus on Voice. Click **10 sec** or hold **Quick Listen** for up to 30 seconds. On XM6 firmware 3.1.5, start from Noise Cancelling, Off or Ambient. Muffle restores the saved Ambient level and Focus on Voice first, then returns to your original mode. Other firmware needs verification. If interrupted, check the current noise setting. See the [hardware checks](docs/xm6-capture.md#temporary-noise-control-on-firmware-315-2026-12-18).
- **Settings > Shortcuts** assigns global combinations to Scenes, noise modes and Quick Listen. No keys are assigned by default. **Overlay** controls visual feedback.
- **Settings > Data** has separate opt-ins for Listening History and battery learning. You can pause or clear either while offline. History estimates active audio output to the connected headset on this Mac while Muffle runs. It needs macOS 14.2 or later. Calls, silent streams and short pauses can count. It cannot see phone playback.
- **Battery learning** shows an **Early estimate** of time until 10% once Muffle observes about 30 percentage points of stable discharge. Enable **Learn discharge rate** in **Settings > Data**. Short sessions count, and you can recharge whenever you like.
  - Click the battery to see the estimate and progress. A dotted circle means learning, a ring shows calibration checks, a pause icon means learning is paused, and circular arrows mean Muffle is rechecking the forecast. When a continuous session runs from the 20% to 30% range down to 10%, Muffle can check its original prediction. When at least four of the last five checks match and all five ranges are narrow enough, a checkmark appears on the clock. Muffle shows a one-time notice for that headset in the active panel.
  - If there are too few recent checks, the estimate stays preliminary. Unreliable readings, excessive uncertainty or a failed accuracy check across five runs hide the range. Clearing battery samples resets learning and calibration. The one-time notice stays dismissed.

Muffle keeps hourly totals for up to 12 months and battery observations for up to 30 days under the user’s Application Support folder. It stores no audio, track names or list of playing apps. The optional app you choose for a Scene is saved locally with that Scene.

## Supported models

Muffle discovers headphones by the Sony Bluetooth control service they advertise and asks for their model name, so custom-renamed headphones work too.

| Model | Status | Notes |
| --- | --- | --- |
| **WH-1000XM6** | **Verified** | Tested against real hardware on firmware 3.1.5. Changing noise control turns Auto Ambient Sound off and sets adaptive sensitivity to Standard. |
| **ULT WEAR (WH-ULT900N)** | **Verified** | An owner confirmed Muffle 0.2.2 works on this model. Battery, codec, firmware, noise control and six-band EQ. Use the headphones' ULT button to change bass mode. [Protocol evidence](docs/models.md#ult-wear-wh-ult900n) |
| **WH-1000XM5, WF-1000XM5** | **Untested** | Built from public protocol notes ([sources](docs/models.md)). Marked **Untested** in the panel until an owner confirms each control. |
| **Other newer-protocol models** (WF-1000XM4, LinkBuds S, LinkBuds Clip, WH-CH720N, WF-C700N, …) | **Detected** | Muffle identifies the model and links to the tester form. It only performs the initial handshake and model query. |
| **Older-protocol models** (WH-1000XM4, WH-1000XM3, …) | **Detected** | Named from Bluetooth without opening a control channel. Newer-protocol reads can reportedly power off the WH-1000XM4. |

### Help test other models

If you have another Sony headset, [submit a model report](https://github.com/sarzgit/muffle/issues/new?template=model-support.yml) even if Muffle only identifies it.

- **WH-1000XM5 / WF-1000XM5:** Already built in. Let us know which controls work (noise control, EQ, DSEE, and battery).
- **WF-1000XM4, LinkBuds S, LinkBuds Clip, WH-CH720N, WF-C700N:** Muffle detects these; sharing your model and firmware version helps add support.
- **WH-1000XM4 / WH-1000XM3:** Older protocol; Muffle does not connect to them yet, and we need owners willing to run safe test builds.

## Requirements

- macOS 14 Sonoma or later (Apple Silicon or Intel)
- Supported Sony headphones paired with your Mac and connected for audio

## Install

### Homebrew

```sh
brew install --cask sarzgit/tap/muffle
```

Homebrew installs both `Muffle.app` and the `muffle` command-line tool on your `PATH`.

### Direct download

Download `Muffle-x.y.z.dmg` from [Releases](https://github.com/sarzgit/muffle/releases), open it, and drag **Muffle** into **Applications**. If you launch Muffle directly from Downloads or the disk image, it will offer to move itself to `/Applications`.

Muffle is signed with a Developer ID and notarized by Apple, so it opens normally on macOS and asks for Bluetooth permission on first launch.

> **One control app at a time:** Sony headphones only accept a single control connection. If Muffle can't connect, force-quit **Sound Connect** on your phone (music keeps playing) and click **Connect**.

## Command line

Muffle ships with a `muffle` CLI inside the app bundle. If you installed via Homebrew, `muffle` is already on your `PATH`. Otherwise, link it from `/Applications`:

```sh
ln -s /Applications/Muffle.app/Contents/MacOS/muffle /usr/local/bin/muffle
```

Usage:

```sh
muffle status
muffle noise off
muffle noise nc
muffle noise ambient 12 voice
muffle eq preset off
muffle eq bands 4 3 2 0 0 0 1 2 3 3
muffle dsee on
```

Your terminal app needs Bluetooth permission (**System Settings > Privacy & Security > Bluetooth**). Quit the menu bar app before running the CLI — both share the headphones' single control connection.

## Safety

Because a wrong Bluetooth command can disrupt or reset headphones, every outgoing command passes a three-layer gate in [OpcodeGate.swift](Sources/MuffleWire/OpcodeGate.swift) before any bytes are encoded:

1. **Permanent deny list:** Always blocks factory reset (`F8`), reboot (`98`), power off (`24`), diagnostic dump (`C4`), and firmware update/transfer commands (`2D`, `34`, `38`, `3E`).
2. **Allow list:** Only opcodes Muffle explicitly uses are permitted.
3. **Exact per-model shape check:** Every read must match the connected model's profile byte-for-byte, and every setter is checked for exact length, sub-type, flags, and value ranges. Unknown models are refused rather than guessed.

Speak-to-Chat is read-only (`muffle status`) because writing it shares the `F8` opcode with factory reset. Muffle never performs firmware updates.

## Troubleshooting

- **"Can't reach the controls":** Force-quit Sound Connect on your phone (the headphones only allow one control connection), quit any other Muffle process, and verify Bluetooth access in **System Settings > Privacy & Security > Bluetooth**.
- **Raw traffic log:** To capture Bluetooth traffic for a bug report:
  ```sh
  defaults write dev.sarzgit.muffle LogTraffic -bool true
  # relaunch Muffle and reproduce the issue, then:
  log show --last 10m --predicate 'subsystem == "dev.sarzgit.muffle"'
  ```
  Logging is off by default. Raw Bluetooth bytes can contain private information. Review the log before sharing it. Turn logging off after reproducing the issue:
  ```sh
  defaults delete dev.sarzgit.muffle LogTraffic
  ```

## Build from source

Requires the Swift 6 toolchain (Xcode Command Line Tools via `xcode-select --install`, or Xcode 16+).

```sh
git clone https://github.com/sarzgit/muffle.git
cd muffle
MUFFLE_ADHOC=1 scripts/build-app.sh
open build/Muffle.app
```

To explore the interface with sample data without connecting headphones, run `open -n build/Muffle.app --args --demo`. The demo does not register shortcuts or launch selected apps. Close its window to quit.

Move `build/Muffle.app` to `/Applications` if you want macOS to remember Bluetooth permission across rebuilds.

For a universal test disk image, run `MUFFLE_ADHOC=1 scripts/package-release.sh`. Test mode forces ad-hoc signing and skips notarization and feed changes. SwiftPM may still need to download dependencies.

The release command uses a Developer ID, submits the app and disk image to Apple, and updates the local Sparkle feed:

```sh
scripts/package-release.sh
```

### Running tests

```sh
swift test --no-parallel
```

Tests run without headphones. They cover frame encoding/decoding (escaping, checksums, streaming), the safety gate, the link state machine (ACKs, sequence numbers, single in-flight request, timeouts), and the panel model against a mock headset. Several fixtures are real replies captured from a WH-1000XM6 (see [docs/xm6-capture.md](docs/xm6-capture.md)).

## Project layout

| Path | Description |
| --- | --- |
| `Sources/MuffleWire` | Frame encoder/decoder, safety gate, link state machine, and command codecs (pure Swift, no Bluetooth) |
| `Sources/MuffleLink` | IOBluetooth discovery, RFCOMM channel handling, and panel state model |
| `Sources/MuffleApp` | SwiftUI controls and Settings in AppKit windows |
| `Sources/muffle` | Command-line tool |
| `Tests/` | Unit tests and real WH-1000XM6 protocol fixtures |
| `scripts/build-app.sh` | Builds `build/Muffle.app` with Developer ID when available, or ad-hoc signing |
| `scripts/package-release.sh` | Builds, signs, notarizes, and packages the universal release DMG |
| `scripts/make-icon.sh` | Converts `Resources/AppIcon.png` into `Resources/AppIcon.icns` |

## Protocol references

Original implementation, built with AI coding tools. No code was copied from other projects. Protocol details (frame layout, escaping, checksums, ACK rules, and opcodes) were learned by studying these MIT-licensed projects and verified against real hardware:

- [Hush](https://github.com/ismoilovdevml/hush)
- [Headroom](https://github.com/Batuhan1999/headroom)
- [XM5 Control](https://github.com/Maadlou/xm5-control-macos)
- [SonyBridge](https://github.com/AmitRajput-Dev/SonyBridge)

No code from Gadgetbridge (AGPL-3.0) is used.

## Community & contributing

- **Questions & feature ideas:** [GitHub Discussions](https://github.com/sarzgit/muffle/discussions)
- **Bug reports & model testing:** [GitHub Issues](https://github.com/sarzgit/muffle/issues)
- **Pull requests:** See [CONTRIBUTING.md](CONTRIBUTING.md). Do not copy code from other projects (AI coding tools are fine if you review and test the result), and every new command requires hardware evidence plus an exact rule in the safety gate.

## License

MIT — see [LICENSE](LICENSE). Muffle includes [Sparkle](https://sparkle-project.org) (MIT) for automatic updates; third-party notices are included in the app and in [Resources/ThirdPartyNotices.txt](Resources/ThirdPartyNotices.txt).
