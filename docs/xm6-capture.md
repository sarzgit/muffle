# WH-1000XM6 Protocol Capture

Recorded on 2026-12-09 (with `F6 0C` added from a second session the same day) using a Sony WH-1000XM6 on firmware 3.1.5 connected to macOS over AAC.

Each row shows the request body Muffle sent and the unescaped reply body returned by the headphones. These replies are used directly as test fixtures in [Capture.swift](../Tests/MuffleWireTests/Capture.swift).

## Read captures

| Request | Reply | Meaning |
| --- | --- | --- |
| `00 00` | `01 00 03 00 30 32 00 00` | Handshake / protocol info |
| `04 02` | `05 02 05 33 2E 31 2E 35` | Firmware `"3.1.5"` (length-prefixed ASCII) |
| `04 00` | ACK only | — |
| `22 00` | `23 00 32 00` | Battery 50%, not charging |
| `22 01` | `23 01 00 00 50 51` | Left/right earbud battery layout (unused on over-ear headphones) |
| `12 02` | `13 02 02` | Active codec: AAC |
| `12 00` | `13 00 {"type":"CS",...}` | JSON diagnostics (Muffle never requests this) |
| `A6 01` | `A7 01 01 00 01 00 01 00 01 00` | Unknown (unused by Muffle) |
| `E6 01` | `E7 01 00` | DSEE Extreme off |
| `66 19` | `67 19 01 01 00 00 14 00 00` | Noise Cancelling, stored ambient level 20 |
| `50 00 01` | `51 04 0A 0D 09 00 00 30 00 31 00 32 00 33 00 20 00 A0 00 A1 00 A2 00` | 10 bands, 13 steps, 9 unnamed presets (Sound Connect labels: Off, Heavy, Clear, Hard, Soft, Game, Manual, Custom 1, Custom 2) |
| `5A 00` | `5B 00 0A 01 00 1F ... 01 3E 80` | Band centers from 31 Hz to 16 kHz (`16000` = `0x3E80`, escaped on the wire) |
| `56 00` | `57 00 A1 0A 0C 0C 0C 0A 06 02 03 04 05 04` | Custom 1: `+6 +6 +6 +4 0 -4 -3 -2 -1 -2` dB |
| `F6 05` | `F7 05 01` | Voice-assistant wake word setting (not Speak-to-Chat; unused by Muffle) |
| `F6 0C` | `F7 0C 01 01` | Speak-to-Chat off (confirmed in Sound Connect), followed by preview flag (`00` = on) |

## Link behavior

- Every request was acknowledged with the sequence bit flipped, and every reply arrived after its ACK.
- The headphones reject a second control connection (`openRFCOMMChannelSync` returns `0xE00002BC`) while Sound Connect on a phone holds the channel.

## Confirmed writes

- **CLI (2026-12-09):** `muffle noise nc`, `muffle dsee off`, and `muffle eq preset "Custom 1"` were each confirmed by readback.
- **Menu bar app (2026-12-09):** Ambient Sound, level slider, Focus on Voice, manual EQ curves, and preset changes were each confirmed by the headphones.
- **Minimum ambient level:** Sending ambient level `0` (`68 19 01 01 01 00 00`) stored level `1`, confirming `1` is the minimum valid level.
- **Observed lockup:** During early testing, noise control once stopped responding to both Muffle and the headphones' physical button (while other settings kept working) until the headphones were restarted; the root cause is unknown.

## Noise-control 9-byte setter (2026-12-10)

The WH-1000XM6 noise-control setter is 9 bytes:

```text
68 19 01 <on> <ambient> <voice> <level> <autoAmbient> <sensitivity>
```

Earlier development builds sent only the first 7 bytes. On 2026-12-10, a 7-byte Ambient set was echoed in a `69 19` notification, but the immediate `67 19` readback came back as Off (`67 19 01 00 01 00 14 00 00`).

Muffle sends all 9 bytes with the final two bytes set to `00 00` (Auto Ambient Sound off, adaptive sensitivity Standard). On the same WH-1000XM6, Off, Noise Cancelling, Ambient Sound, and ambient levels 1, 12, 16, and 20 all read back in both `69 19` and `67 19` exactly as sent.

## Temporary noise control on firmware 3.1.5 (2026-12-18)

A WH-1000XM6 on firmware 3.1.5 reported these results using the existing gated 9-byte setter. Each observation below compared the notification with a fresh noise query. No new command is needed.

| Start | Temporary mode | Requested return | Observed return |
| --- | --- | --- | --- |
| Ambient 3, voice off | Ambient 20, voice on | Ambient 3, voice off | Both fields restored |
| Ambient 12, voice off | Ambient 20, voice on | Ambient 12, voice off | Both fields restored |
| Cancel, stored level 12, voice off | Ambient 20, voice on | Cancel, stored level 12, voice off | Cancel, stored level 20, voice on |
| Off, stored level 12, voice off | Ambient 20, voice on | Off, stored level 12, voice off | Off, stored level 20, voice on |

In Cancel and Off the stored voice flag can be 1. It has no effect on the active mode. The headset retained the temporary level and voice flag in those modes, so a direct return cannot restore the full state. Never retry a failed restoration automatically. For recovery during the test, setting the desired level and voice while in Ambient and then choosing Cancel restored the original full report. Keep other firmware gated until independently verified.


### Verified staged restoration

On the same firmware, a planned two-step return restored the complete report in both Cancel and Off. For each mode we tried a stored level of 3 with voice disabled and 12 with voice enabled. From Ambient 20 with voice enabled, first set the saved Ambient level and voice flag while still in Ambient. Wait for confirmed readback before requesting the original mode. The final notification and fresh read agreed in all four trials, including the retained voice bit when it was on.

The integrated controller also returned to the exact pre-hold state from each of Cancel, Off and Ambient with a panel refresh and battery poll requested during the hold. The remembered voice preference, EQ and DSEE remained unchanged. If the saved Ambient pair already matches, skip its write. If a reply conflicts, the session changes or the first step cannot be verified, never send the next step. No failed write is retried.

A matching notification can arrive after the read reply. On a 3.1.5 hold, one level-20 notification followed the matching full reply by 34 ms. Before a subsequent noise write, the controller waits for the outstanding Ambient notification and repeats the fresh read if it had to wait. Missing or conflicting confirmation stops the sequence and surfaces manual recovery. The headset has no conditional write, so the final physical-button race remains possible.

## Unsolicited 10-band EQ notification subtype `0x04` (2026-12-31)

Captured live on WH-1000XM6 firmware 3.1.5 during W8 CLI validation:

- After `58 00 30 00` (Heavy preset), the headphones emitted `59 04 30 0A 0A 0A 05 05 06 06 06 06 06 06` before replying `57 00 30 0A 0A 0A 05 05 06 06 06 06 06 06` to `56 00`.
- After `58 00 A0 0A 0C 0C 0C 03 03 06 08 08 07 08` (Manual curve), the headphones emitted `59 04 A0 0A 0C 0C 0C 03 03 06 08 08 07 08` before replying `57 00 A0 0A 0C 0C 0C 03 03 06 08 08 07 08` to `56 00`.

The unsolicited `0x59` notification uses subtype `0x04` (matching `51 04` capability), while the explicit `56 00` readback reply keeps subtype `0x00` (`57 00`). Muffle accepts `59 04` strictly for exact 14-byte, 10-band, center-6 WH-1000XM6 notifications and continues to reject `57 04` and non-XM6 `59 04` frames.
