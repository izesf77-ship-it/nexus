# Backend MVP (Stage 4)

## Реализовано
- Регистрация по username + recovery key (Argon2id), без обязательного телефона.
- Сессии: access/refresh, ротация, reuse detection, WS ticket, отзыв (internal/session).
- Устройства: Ed25519 certificate, подписанный account key; список/переименование/отзыв.
- KeyPackages: загрузка, статус, одноразовая выдача.
- Личные чаты: создание, список, история, read receipts, sync/ack.
- Сообщения: MLS-конверты (mls_application/commit/proposal), идемпотентность, outbox.
- Вложения: init/chunk/complete/download, только ciphertext, sha256, лимит 2 GiB.
- Контакты, блокировки, поиск по username, push-token storage.
- Команда: cmd/nexus-mvp.

## Не реализовано (честно)
- Passkeys/WebAuthn: endpoint'ов нет; вход по recovery key.
- WebSocket в MVP: клиенты используют /v1/sync (WS остаётся в POC).
- Редактирование/удаление/реакции/ответы/пересылка на уровне API.
- S3: интерфейс BlobStore есть, реализован только LocalBlobStore.
- APNs: только регистрация токена, отправки нет.
- Support/Admin/Moderation: не реализованы.

## Тест
`TestMVPBackendChain` — регистрация, логин, устройства, keypackage, чат, отправка,
sync, offline, вложения, порча hash, отзыв устройства, refresh reuse, рестарт сервера.
