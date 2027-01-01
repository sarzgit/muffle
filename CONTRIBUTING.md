# Contributing to Muffle

Thanks for wanting to help. Because Muffle talks directly to headphones over Bluetooth, a wrong byte can do more than show the wrong label — it can lock up or reset hardware. The rules below focus on hardware safety and clean licensing.

## Hard rules

These are non-negotiable. Pull requests that break any of them will be closed.

1. **No copied code.** Do not copy code from other projects (especially AGPL projects such as Gadgetbridge). Reading MIT-licensed projects to understand protocol bytes is fine, and using AI coding tools is fine, as long as the implementation is original and you review and verify what you submit.
2. **Never weaken either safety layer.** Factory reset (`F8`), reboot (`98`), power off (`24`), diagnostic dump (`C4`), and firmware update/transfer commands (`2D`, `34`, `38`, `3E`) must stay permanently blocked in both [Blood/MuffleCore/wire](Blood/MuffleCore/wire) and the independent Swift outgoing-frame validator in [Sources/MuffleLink](Sources/MuffleLink). Muffle will never support firmware updates.
3. **Every command needs an exact safety rule.** New reads and setters must be gated by opcode, sub-type, length, flags, and value ranges for the specific model profile, with unit tests proving valid commands pass and invalid ones are rejected.
4. **No guessed bytes.** Every new command requires hardware evidence: a captured reply from real headphones, or a write verified by reading the state back. Document your captures in [docs/xm6-capture.md](docs/xm6-capture.md) or a new capture file for that model.
5. **No Sony branding in the app.** Never use "Sony", "Sound Connect", or model names in the app name, icon, or bundle identifier. They belong only in documentation alongside the non-affiliation notice.

## Adding another headphone model

Each supported model has its own command profile in [DeviceProfile.swift](Sources/MuffleWire/DeviceProfile.swift), selected from the model string the headphones report. Models without a profile are identified only — never controlled — because opcodes vary across generations (for example, on the WH-1000XM4, a newer-protocol battery read can reportedly power the headphones off).

To add a model:

- Create a dedicated `DeviceProfile` and document your protocol sources in [docs/models.md](docs/models.md).
- Add a read-only capture from real hardware as test fixtures.
- Have an owner test every control and confirm the results.
- Keep the model marked **Untested** in `README.md` and `DeviceProfile.swift` until every control has been verified on real hardware.

Don't write Swift? Opening a [Support my headphones](https://github.com/sarzgit/muffle/issues/new?template=model-support.yml) issue with your model and firmware version helps just as much.

## Before opening a pull request

- `scripts/build-blood.sh` and `Tests/ControlABI/check.sh` pass (pinned Blood `0.0.28`).
- `swift test --no-parallel` and `python3 Tests/ReleaseScriptsTests.py` pass (no headphones required).
- `MUFFLE_ADHOC=1 scripts/build-app.sh` succeeds (plus `scripts/build-blood-ui.sh --release` when touching UI or host code), and you have tested your change in the app or via `muffle` on real hardware. Mention the model and firmware you tested, or state clearly if you could not test on hardware.
- Include before-and-after screenshots for any UI change (`MuffleApp --snapshot out.png` or `MuffleBloodUI --snapshot out.png` renders the panel offline without headphones).
- Keep PRs focused on one change with a clear explanation of what changed and why.

## Code style

- Blood 0.0.28 (`Blood/MuffleCore`, `Blood/MuffleUIKit`, `Blood/MuffleUI`) owns pure protocol, safety gate, session state, metrics/battery math, scene rules, CLI planning, and UI state projections (zero `std.crypto` or `pkg/tls` usage).
- Swift 6 with strict concurrency enabled owns Apple OS frameworks (`IOBluetooth`, `CoreAudio`, `CryptoKit`, `SwiftUI`, `SceneKit`, `AppKit`, `Carbon`, `SMAppService`, `Sparkle`) plus the independent outgoing-frame safety backstop in `MuffleLink`. [Sparkle](https://sparkle-project.org) (app target only) is the only external Swift dependency; open an issue before proposing another.
- Write comments that explain *why*, especially hardware quirks learned from real headphones.
- Keep the menu bar panel minimal: avoid adding UI copy unless it helps someone make a decision or solve a problem.

## Reporting bugs & security issues

- **Bugs:** Use the [Bug report](https://github.com/sarzgit/muffle/issues/new?template=bug.yml) template. A raw traffic log makes headphone-side bugs much easier to diagnose (instructions are in the form).
- **Security:** Do not open a public issue. Use **Report a vulnerability** on the repository's [Security tab](https://github.com/sarzgit/muffle/security) (see [SECURITY.md](SECURITY.md)).

## Community

Be respectful and assume good intent — see [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md). Muffle is a solo hobby project, so replies may take a few days.

By contributing, you agree that your contributions are licensed under the [MIT license](LICENSE).
