# Changelog

All notable changes to Muffle, newest first.

## 0.4.1 (unreleased)

- Muffle’s new app icon keeps the blue headphones and replaces the waveform with a pair of closed eyes.

## 0.4.0

- The Bloody Upgrade Part II brings a new menu bar panel built in Blood and rendered with Metal. Your Crema themes, EQ controls and scenes carry over.
- Muffle now uses Blood for headphone commands, session state, listening history and battery estimates.
- The Bluetooth connection no longer runs a repeating timer while it is waiting for work.
- Fixed EQ changes on the WH-1000XM6 when the headphones report the new settings during an update.
- This release requires Apple Silicon and macOS 15 or later. Intel Macs and Macs on macOS 14 can keep using Muffle 0.3.0.

## 0.3.0

- Crema is the default panel on Apple Silicon and Intel. Switch between light and dark with the sun or moon.
- Rotate the 3D headphones and drag the EQ curve to adjust individual bands. Noise controls sit beside the graph.
- Open Muffle from Finder or Spotlight to see your controls if the menu bar icon is hidden.
- On WH-1000XM6, click the battery for estimates and calibration progress. A one-time notice appears in the panel when calibration passes.
- ULT WEAR is marked verified after an owner confirmed support in 0.2.2.

## 0.2.2 (2026-12-27)

- Added ULT WEAR (WH-ULT900N) support for battery, codec, firmware, noise control and six-band EQ. EQ edits preserve the current ULT mode. This model is marked Untested pending confirmation with Muffle on real headphones.

## 0.2.1 (2026-12-26)

- Listening History opens faster and switches between Day, Week and Month more quickly, especially with a long listening history.
- Manage > Data now checks for listening history without sorting every saved entry.

## 0.2.0 (2026-12-21)

- Added editable Scenes with six original icons, verified settings and an optional signed app launch on WH-1000XM6.
- Added Quick Listen from Noise Cancelling, Ambient and Off on WH-1000XM6 firmware 3.1.5, configurable global shortcuts and an optional feedback overlay.
- Added local, opt-in listening history and battery learning. Early time estimates appear after about 30 percentage points of stable discharge and improve with use.
- Added an offline demo with sample data.

## 0.1.1 (2026-12-11)

- Replaced the fixed menu bar popover with a single draggable panel toggled by the menu bar headphone icon, so two Muffle panels never appear at once.
- Reopening the panel from the menu bar icon after dragging and closing it always returns it to its original position under the icon.
- Added standard `⌘W` (close) and `⌘Q` (quit) shortcuts when the panel is focused.
- Faster Bluetooth I/O and control responses: switched RFCOMM writes to non-blocking `writeAsync` so the UI thread never stalls on Bluetooth sends, and pipelined setter writes with their readback confirmation with zero async hop.
- Faster cold connect and reconnect: caches static per-headset EQ metadata and firmware so repeat launches skip the two largest Bluetooth reads before showing controls (refreshing them in the background right after), tries reconnecting at 0.4 seconds when headphones power on, and defers refresh work until after warm-open first paint.

## 0.1.0 (2026-12-11)

First public release, verified on the WH-1000XM6.

- Native macOS menu bar app (macOS 14+, Apple Silicon and Intel) with battery level (including left, right, and case on earbuds), active Bluetooth codec, and firmware version.
- Noise control for Off, Noise Cancelling, and Ambient Sound (levels 1–20 plus Focus on Voice). On the WH-1000XM6, changing noise control from Muffle turns Auto Ambient Sound off and sets adaptive sensitivity to Standard.
- Equalizer presets and a draggable curve (10 bands on the WH-1000XM6; Clear Bass + 5 bands on the WH-1000XM5 and WF-1000XM5) with VoiceOver band labels.
- DSEE Extreme toggle and read-only Speak-to-Chat status in the `muffle` CLI.
- Automatic model discovery by Bluetooth control service and reported model name: verified on WH-1000XM6, built in as untested for WH-1000XM5 and WF-1000XM5, and detection-only for other Sony models (never opening a control channel to older XM4/XM3 protocol headphones).
- Three-layer safety gate checking every outgoing command against a permanent deny list, allow list, and exact per-model shape rules.
- Bundled `muffle` command-line tool (`status`, `noise`, `eq`, `dsee`, and read-only `probe`).
- Signed and notarized universal DMG with optional Move to Applications, Open at login, and automatic updates via Sparkle with signed update feeds.
- Opt-in raw Bluetooth traffic logging for troubleshooting.
