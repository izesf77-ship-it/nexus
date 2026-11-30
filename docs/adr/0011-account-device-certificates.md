# ADR-0011: Account signing key and device certificates

- **Статус:** proposed (дизайн Stage 3, реализация Stage 4)
- **Дата:** 2026-11-30
- **Контекст:** сервер хранит KeyPackage и `device_id`; он может незаметно
  подменить устройство, вставив свой leaf в MLS-группу.

## Решение

- Каждое устройство имеет Ed25519 device key (уже есть).
- Аккаунт имеет Ed25519 **account signing key**, создаваемый на первом
  устройстве; приватный ключ не покидает устройства/зашифрованный backup.
- Сервер хранит публичный account key и **device certificates**:
  `account_id, device_id, device_pubkey, issued_at, capabilities, signature`.
- Новое устройство добавляется только с сертификатом, подписанным account key
  существующего устройства (QR + код подтверждения).
- Отзыв — подписанный revocation; сервер отзывает сессию и инициирует MLS
  remove.
- Клиенты проверяют подпись сертификата и сверяют `device_pubkey` с MLS leaf;
  safety number считается по `(account_id, device_pubkey)`.

## Почему не иначе

- Только MLS BasicCredential — сервер полностью доверенный, подмена незаметна.
- X.509-подобная PKI — избыточна для продукта.
- Собственная схема привязки — риск самодельной криптографии.

## Последствия

- Сервер не может создать устройство без account key.
- Нужны: хранение account key, recovery, UX подтверждения, схема БД.
- Остаётся необходимость сравнивать safety number до внедрения key
  transparency (ADR/KEY_TRANSPARENCY.md).
- Требуется отдельный аудит модели.
