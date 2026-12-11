# Model Profiles and Protocol Sources

Muffle uses one command profile per supported model ([DeviceProfile.swift](../Sources/MuffleWire/DeviceProfile.swift)). The safety gate only allows the exact read commands listed in the active profile and setters that match its validated shape.

Before a headset identifies itself, Muffle only permits the initial handshake (`00 00`), model query (`04 01`), and firmware query (`04 02`) — and only over the newer (v2) Bluetooth control service record.

## Verified

### WH-1000XM6

Captured and verified against real hardware on firmware 3.1.5. See [xm6-capture.md](xm6-capture.md) for the recorded wire traffic and confirmed writes.

## Untested (built in)

### WH-1000XM5 and WF-1000XM5

Built in and marked **Untested** in the app until owners confirm each control on real hardware. Command layouts come from public, MIT-licensed protocol notes and captures:

| Feature | WH-1000XM5 | WF-1000XM5 |
| --- | --- | --- |
| Handshake | `01 00 03 00 20 16 00 00` (fw 2.5.1) | `01 00 03 00 30 18 00 00` (fw 6.1.0) |
| Battery | `22 00` | `22 09` (left/right), `22 0A` (case) |
| Noise control | `66 17`, set `68 17 01 <on> <ambient> <voice> <level>` | Same |
| Equalizer | `50 00 01`, `56 00`; Clear Bass + 5 bands, 21 steps, center `0A` | Same |
| DSEE Extreme | `E6 01`, set `E8 01 <on>` | Same |
| Speak-to-Chat (read-only) | `F6 0C` | `F6 0C` |

**Sources:**

- [omarchy-sony-xm5 protocol notes](https://github.com/enxy0/omarchy-sony-xm5/blob/main/docs/protocol.md) — WH-1000XM5 and WF-1000XM5 captures and round trips
- [SonyHeadphonesClient](https://github.com/mos9527/SonyHeadphonesClient) — WF-1000XM5 captures and protocol definitions
- [XM5 Control](https://github.com/Maadlou/xm5-control-macos) and [Headroom](https://github.com/Batuhan1999/headroom) — WH-1000XM5 hardware tests

## Detected only

- **LinkBuds S:** Requires extra setup reads (`02 00`, `06 00`) before answering feature requests, so Muffle currently identifies it without controlling it.
- **WF-1000XM4:** Uses a different noise-control sub-type (`15`).
- **Older-protocol models (WH-1000XM4, WH-1000XM3, …):** Use a separate command table where a newer-protocol battery read can reportedly power the headphones off ([report](https://github.com/AmitRajput-Dev/SonyBridge/issues/1)). Muffle names these from Bluetooth and never opens a control channel to them.

Want to help add your headphones? Open a [Support my headphones](https://github.com/sarzgit/muffle/issues/new?template=model-support.yml) issue.
