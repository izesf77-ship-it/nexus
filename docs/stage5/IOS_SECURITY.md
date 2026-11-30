# iOS Security

- Account key (Curve25519) и MLS storage key — Keychain, AfterFirstUnlockThisDeviceOnly.
- MLS state — Rust encrypted storage, не Swift.
- Push payload не содержит текста; APNs отправка не реализована.
- TLS не отключается; base URL из Info.plist.
- Не реализовано: biometric gate, jailbreak checks, certificate pinning.
