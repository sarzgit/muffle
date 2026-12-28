# Model Profiles and Protocol Sources

Muffle uses one command profile per supported model ([DeviceProfile.swift](../Sources/MuffleWire/DeviceProfile.swift)). The safety gate only allows the exact read commands listed in the active profile and setters that match its validated shape.

Before a headset identifies itself, Muffle only permits the initial handshake (`00 00`), model query (`04 01`), and firmware query (`04 02`) — and only over the newer (v2) Bluetooth control service record.

## Verified

### WH-1000XM6

Captured and verified against real hardware on firmware 3.1.5. See [xm6-capture.md](xm6-capture.md) for the recorded wire traffic and confirmed writes.

### ULT WEAR (WH-ULT900N)

An owner confirmed that Muffle 0.2.2 worked on ULT WEAR. The report did not specify firmware or list individual controls.

Muffle matches the complete model reply after the v2 handshake. The table 1 captures below come from other apps.

| Request | Captured reply | Meaning |
| --- | --- | --- |
| `00 00` | `01 00 03 00 20 02 00 00` | v2 |
| `04 01` | `05 01 08 55 4C 54 20 57 45 41 52` | ULT WEAR |
| `04 02` | `05 02 05 32 2E 31 2E 30` | Firmware 2.1.0 |
| `22 00` | `23 00 4D 00` | 77%, discharging |
| `12 02` | `13 02 02` | AAC |
| `66 17` | `67 17 01 01 00 00 14` | Noise cancelling, stored level 20 |
| `50 03 01` | `51 03 06 15 0A 0C` then 12 presets | Six bands, 21 steps, one extra field before the preset count |
| `56 03` | `57 03 A0 01 06 11 0C 08 0B 0D 0F` | Manual, ULT 1, Clear Bass +7, then +2, -2, +1, +3, +5 |

- [Open Headphones Connect owner trace](https://github.com/yaay/open-headphones-connect/issues/1) covers the first seven rows and the owner's noise-mode tests. The [v0.2.0 layout](https://github.com/yaay/open-headphones-connect/blob/v0.2.0/src-tauri/src/protocol/v2.rs) uses seven bytes for `68 17 01 <on> <ambient> <voice> <level>`. [Firmware 2.0.7 readbacks](https://github.com/Leonard013/sony-ult-ctl/pull/1) confirm the final byte sets the ambient level. Muffle uses levels 1 through 20 and confirms changes with `66 17`.
- [SonyBridge hardware report](https://github.com/AmitRajput-Dev/SonyBridge/pull/35) covers the final row and Clear Bass ordering. [ConnectFlyout capture fixtures](https://github.com/artistro08/ConnectFlyout/commit/8784417d88919f61f62d63631882005c032ea725) and an [owner's test](https://github.com/artistro08/ConnectFlyout/issues/2#issuecomment-5931398886) support `58 03 <preset> <mode> 00` and `58 03 A0 <mode> 06 <six levels>`. Each level is 0 through 20, with 10 flat. Muffle reads `56 03` before and after editing, preserving mode 0, 1 or 2. The XM5 format can shift the bands or silently leave EQ unchanged.
- DSEE writes lack confirmed readback. DSEE, Speak-to-Chat, Scenes and Quick Listen stay disabled on this profile.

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
