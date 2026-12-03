# iOS Security

- Account key (Curve25519) и MLS storage key — Keychain, AfterFirstUnlockThisDeviceOnly.
- Recovery key генерируется на устройстве (20 байт, base32) и на сервер не уходит.
  Сервер хранит Argon2id производного секрета и escrow-блоб, запечатанный ChaCha20-Poly1305
  ключом из recovery key. Подробности — `RECOVERY.md`.
- MLS state — Rust encrypted storage, не Swift.
- Push payload не содержит текста; APNs отправка не реализована.
- TLS не отключается; base URL из Info.plist.
- Не реализовано: biometric gate, jailbreak checks, certificate pinning.
