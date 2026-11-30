# Device Trust Implementation

Реализовано на сервере:
- account_keys (Ed25519 публичный ключ аккаунта).
- device_certificates: account_id, device_id, public_key, подпись, issued_at.
- Проверка подписи при login; отзыв устройства подписывается account key.
- Уникальность public_key; отзыв сессий устройства; журнал security_events.

Не реализовано:
- QR-верификация и сравнение fingerprint в UI (iOS-экран Devices — заготовка).
- Safety number на клиенте (только серверная модель).
- Key transparency (дизайн в docs/stage3/KEY_TRANSPARENCY.md).
