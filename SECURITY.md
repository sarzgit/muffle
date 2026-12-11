# Security Policy

## Reporting a vulnerability

Please do not report security issues in a public GitHub issue. Instead, use **Report a vulnerability** on the repository's [Security tab](https://github.com/sarzgit/muffle/security) so the issue can be fixed before public disclosure.

In particular, please report:

- Any way to make Muffle send a command that [OpcodeGate.swift](Sources/MuffleWire/OpcodeGate.swift) should block (factory reset, reboot, power off, diagnostic dump, or firmware update commands).
- Any bug that causes Muffle to send commands to headphones the user did not select.
- Any flaw in update verification or bundle installation.

Only the latest release receives security fixes. Muffle is a one-person hobby project, so expect a response within about a week.

## How updates are verified

Muffle uses [Sparkle](https://sparkle-project.org) for automatic updates. The update feed ([appcast.xml](appcast.xml) on `main`) is fetched over HTTPS and signed with Muffle's EdDSA update key (`SURequireSignedFeed`); unsigned or tampered feeds are rejected.

Each release DMG is signed with the EdDSA update key and notarized by Apple under the maintainer's Developer ID. Before extracting an update (`SUVerifyUpdateBeforeExtraction`), Sparkle verifies that the downloaded DMG passes either:

- the EdDSA signature matching the update key embedded in the installed app, or
- an Apple Developer ID signature from the same team as the installed app (allowing key rotation if the EdDSA key is ever lost or compromised).

After opening the disk image, Sparkle also verifies the new app bundle's code signature and blocks downgrades to older versions. Because holding either the EdDSA private key or the Developer ID signing key is sufficient to sign an update, both private keys are kept off CI and stored only in the maintainer's macOS Keychain and an offline encrypted backup.
