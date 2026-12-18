# NEXUS — HTTP API Reference (v1, draft)

**Base URL:** `https://api.nexus.chat/v1`
**Формат:** JSON (`application/json`), ошибки — `application/problem+json`
**Аутентификация:** `Authorization: Bearer <access_token>` + `X-Device-Id`
**Версия:** v1 (draft, Stage 1)
**Связанные документы:** `PROTOCOL.md` (семантика), `DATABASE.md` (модель), `SECURITY.md`, `docs/stage5/TELEGRAM_PARITY.md` (что из функциональности закрыто)

> **Важно.** Разделы 2–12 — это проектная спецификация: они описывают целевой контракт и местами расходятся с тем, что реально отдаёт MVP (например, реакции в спецификации висят на `/messages/{id}/reactions`, а в коде — на `/chats/{id}/messages/{message_id}/reaction`). **Фактические пути MVP, включая профиль, аватары, действия с сообщениями и настройки чата, собраны в §18.**

---

## 1. Общие правила

### 1.1. Заголовки

| Заголовок | Направление | Обязателен | Назначение |
|---|---|---|---|
| `Authorization` | → | да (кроме auth) | `Bearer <token>` |
| `X-Device-Id` | → | да | идентификатор устройства |
| `X-Request-Id` | → | нет | трассировка; сервер возвращает тот же |
| `Idempotency-Key` | → | для POST-мутаций | повтор безопасен |
| `If-Match` | → | для PATCH | optimistic concurrency (revision) |
| `RateLimit-Limit/Remaining/Reset` | ← | — | лимиты |
| `Retry-After` | ← | при 429/503 | секунды |
| `Sunset` | ← | при депрекации | дата |

### 1.2. Формат ответа

Успех — объект или `{ "data": ..., "next_cursor": "..." }` для списков.
Ошибка — RFC 9457:

```json
{
  "type": "https://docs.nexus.chat/errors/forbidden",
  "title": "Forbidden",
  "status": 403,
  "code": "forbidden",
  "detail": "Not a member of this chat",
  "request_id": "01J8Z...",
  "retryable": false
}
```

### 1.3. Пагинация

Только cursor-based:

```http
GET /v1/chats/{chat_id}/messages?limit=50&before_seq=4211
```

```json
{ "data": [...], "next_cursor": "4190", "has_more": true }
```

Никаких `offset` — они ломаются при вставках.

### 1.4. Идемпотентность

Для `POST` с побочными эффектами обязателен `Idempotency-Key` (или `client_msg_id` в теле). Сервер хранит результат 24 часа: повтор возвращает тот же статус и тело.

### 1.5. Версионирование

`/v1` — мажор. Новые поля добавляются без изменения версии. Удаление — `/v2` + 6 месяцев поддержки.

---

## 2. Auth

> **Что реально работает в Stage 5.** Паролей и passkey нет: аккаунт
> создаётся после подтверждения email, вход — по recovery key. Эндпоинты
> `POST /v1/registrations`, `/v1/registrations/{id}/verify`,
> `/v1/registrations/{id}/resend`, `POST /v1/auth/login` и
> `POST /v1/auth/refresh`. Подробности и лимиты — в
> [`docs/stage5/REGISTRATION.md`](docs/stage5/REGISTRATION.md).
> Таблица ниже — проектный черновик раннего этапа; passkey и OTP-эндпоинты
> в коде отсутствуют.

| Метод | Путь | Назначение |
|---|---|---|
| POST | `/auth/otp/start` | запросить код (email/phone) |
| POST | `/auth/otp/verify` | подтвердить код, получить сессию |
| POST | `/auth/passkey/register/options` | WebAuthn options для регистрации |
| POST | `/auth/passkey/register/verify` | завершить регистрацию passkey |
| POST | `/auth/passkey/login/options` | WebAuthn options для входа |
| POST | `/auth/passkey/login/verify` | завершить вход |
| POST | `/auth/refresh` | обновить access-токен |
| POST | `/auth/logout` | завершить сессию |
| GET | `/auth/recovery/status` | состояние recovery |
| POST | `/auth/recovery/verify` | восстановление по recovery key |

### 2.1. `POST /auth/otp/start`

```json
{ "channel": "email", "value": "user@example.com", "purpose": "register" }
```

```json
{ "challenge_id": "01J8Z...", "expires_in": 300, "retry_after": 60 }
```

Ограничения: 3 запроса / 10 мин на идентификатор, 10 / час на IP.

### 2.2. `POST /auth/otp/verify`

```json
{ "challenge_id": "01J8Z...", "code": "123456", "device": { "platform": "ios", "name": "iPhone 15", "app_version": "1.0.0" } }
```

```json
{
  "access_token": "...",
  "refresh_token": "...",
  "expires_in": 900,
  "user": { "id": "01J8Z9...", "display_name": "Alex", "username": "alex" },
  "device": { "id": "01J8Z8...", "created_at": "..." },
  "is_new_user": true
}
```

Код — 6 цифр, TTL 5 минут, максимум 5 попыток, затем challenge инвалидируется.

### 2.3. `POST /auth/refresh`

```json
{ "refresh_token": "..." }
```

Ротация: старый токен помечается использованным; повторное использование → `401 token_reused` + отзыв сессии.

---

## 3. Пользователи

| Метод | Путь | Назначение |
|---|---|---|
| GET | `/users/me` | текущий профиль |
| PATCH | `/users/me` | обновить профиль |
| DELETE | `/users/me` | удалить аккаунт (grace 30 дней) |
| GET | `/users/{user_id}` | профиль (с учётом приватности) |
| GET | `/users/by-username/{username}` | поиск по username |
| POST | `/users/lookup` | пакетный поиск по username/phone-hash |
| GET | `/users/{user_id}/privacy` | настройки приватности (свои) |
| PUT | `/users/me/privacy` | изменить приватность |
| POST | `/users/{user_id}/block` | блокировать |
| DELETE | `/users/{user_id}/block` | разблокировать |
| GET | `/users/me/blocks` | список блокировок |
| GET | `/users/me/contacts` | контакты |
| PUT | `/users/me/contacts` | синхронизировать контакты (только хеши) |

### 3.1. `PATCH /users/me`

```json
{ "display_name": "Alex", "bio": "Building NEXUS", "avatar_media_id": "01J8ZD..." }
```

Все поля необязательные: отсутствующее поле не трогается, `avatar_media_id: null` стирает фото.

Валидация: `display_name` 1–64, `bio` ≤ 512.

**Юзернейм** — только латинские буквы: `^[a-z]{4,32}$`. Подчёркивания, дефисы, точки, запятые и пробелы запрещены. Зарезервированы `nexus`, `support`, `admin`, `moderator`, `official`, `system`, `security`, `help`, `info`, `news`, `team`, `api`, `www`, `root`, `staff`, `mail` и их производные (проверяет SQL-функция `nexus_reserved_username()`). Смена — не чаще 5 раз в сутки (`profile:username:day`). Занятый юзернейм — `409 username_taken`, зарезервированный — `409 username_reserved`.

### 3.1.1. `POST /users/me/avatar`

`multipart/form-data`, поле `file`. Только JPEG и PNG, ≤ 4 МиБ, ≤ 16 Мп. Клиент присылает уже обрезанный квадрат (iOS режет 512×512). Ответ — обновлённый объект пользователя с `avatar_url`. Старое фото помечается `deleted` и удаляется из блоб-хранилища. Лимит — 10 смен в час.

### 3.1.2. `DELETE /users/me/avatar`

Стирает фото, аккаунт откатывается к инициалам. Ответ — обновлённый пользователь без `avatar_url`.

### 3.2. `POST /users/lookup`

```json
{ "usernames": ["alex","maria"], "phone_hashes": ["base64..."] }
```

Возвращает только тех, кто разрешил поиск; телефон — по HMAC-хешу, не в открытом виде.

---

## 4. Устройства и сессии

| Метод | Путь | Назначение |
|---|---|---|
| GET | `/devices` | список устройств |
| DELETE | `/devices/{id}` | отозвать устройство |
| POST | `/devices/link/start` | начать линковку (QR) |
| POST | `/devices/link/confirm` | подтвердить линковку |
| GET | `/devices/link/{token}` | статус линковки (polling) |
| POST | `/devices/{id}/verify` | подтвердить safety number |
| PUT | `/devices/{id}/push-token` | обновить push-токен |
| GET | `/sessions` | активные сессии |
| DELETE | `/sessions/{id}` | завершить сессию |

### 4.1. `POST /devices/link/start`

```json
{ "platform": "desktop", "name": "MacBook Pro" }
```

```json
{ "link_token": "01J8Z...", "qr_payload": "nexus://link?t=01J8Z...", "expires_in": 120 }
```

### 4.2. `POST /devices/link/confirm`

```json
{ "link_token": "01J8Z...", "device_public_key": "base64...", "signature": "base64..." }
```

Требует авторизации существующего устройства. После подтверждения новое устройство получает сессию (через polling/WS).

---

## 5. Ключи (E2EE)

| Метод | Путь | Назначение |
|---|---|---|
| PUT | `/keys/devices/{device_id}` | опубликовать identity/signed prekey |
| GET | `/keys/users/{user_id}` | ключи всех активных устройств |
| POST | `/keys/keypackages` | загрузить MLS KeyPackages |
| GET | `/keys/keypackages/{user_id}` | получить KeyPackage для добавления в группу |
| POST | `/keys/backup` | сохранить шифрованный backup |
| GET | `/keys/backup` | получить backup (только владелец) |

### 5.1. `PUT /keys/devices/{device_id}`

```json
{
  "identity_key": "base64...",
  "signed_prekey": { "key": "base64...", "signature": "base64..." },
  "one_time_prekeys": ["base64...", "..."],
  "mls_credential": { "signature_key": "base64..." }
}
```

Сервер проверяет подпись и соответствие `device_id`; хранит только публичные части.

---

## 6. Чаты

| Метод | Путь | Назначение |
|---|---|---|
| GET | `/chats` | список чатов (диалоги) |
| POST | `/chats` | создать чат (direct/group) |
| GET | `/chats/{id}` | информация о чате |
| PATCH | `/chats/{id}` | изменить (название, аватар) |
| DELETE | `/chats/{id}` | покинуть/удалить |
| GET | `/chats/{id}/members` | участники |
| POST | `/chats/{id}/members` | добавить участника |
| DELETE | `/chats/{id}/members/{user_id}` | удалить участника |
| PUT | `/chats/{id}/members/{user_id}/role` | изменить роль |
| POST | `/chats/{id}/invites` | создать приглашение |
| GET | `/chats/{id}/invites` | список приглашений |
| DELETE | `/chats/{id}/invites/{code}` | отозвать |
| POST | `/chats/join/{code}` | войти по приглашению |
| POST | `/chats/{id}/read` | отметить прочитанным |
| PUT | `/chats/{id}/draft` | сохранить черновик |
| GET | `/chats/{id}/pins` | закреплённые |
| POST | `/chats/{id}/pins` | закрепить |
| DELETE | `/chats/{id}/pins/{message_id}` | открепить |

### 6.1. `POST /chats`

```json
{ "type": "direct", "member_id": "01J8Z9..." }
```

```json
{
  "id": "01J8ZA...",
  "type": "direct",
  "encryption": "mls",
  "created_at": "2026-11-30T10:00:00Z",
  "members": [{ "user_id": "01J8Z9...", "role": "member" }]
}
```

Для `direct` — идемпотентно: повторный вызов возвращает существующий чат.

### 6.2. `GET /chats?limit=50&cursor=...`

```json
{
  "data": [
    {
      "id": "01J8ZA...",
      "type": "direct",
      "title": null,
      "peer": { "id": "01J8Z9...", "display_name": "Maria", "avatar_media_id": null },
      "last_message": { "id": "01J8ZB...", "created_at": "...", "type": "text" },
      "unread_count": 2,
      "peer_read_seq": 4210,
      "peer_delivered_seq": 4212,
      "pinned": false,
      "muted_until": null
    }
  ],
  "next_cursor": "...",
  "has_more": true
}
```

---

## 7. Сообщения

| Метод | Путь | Назначение |
|---|---|---|
| GET | `/chats/{id}/messages` | история (cursor) |
| POST | `/chats/{id}/messages` | отправить |
| GET | `/messages/{id}` | одно сообщение |
| PATCH | `/messages/{id}` | редактировать |
| DELETE | `/messages/{id}` | удалить |
| POST | `/messages/{id}/reactions` | добавить реакцию |
| DELETE | `/messages/{id}/reactions/{emoji}` | убрать |
| GET | `/messages/{id}/revisions` | история изменений |
| GET | `/messages/search?q=` | поиск (не-E2EE) |
| POST | `/messages/{id}/forward` | переслать |

### 7.1. `POST /chats/{id}/messages`

```json
{
  "client_msg_id": "018f3c...",
  "type": "text",
  "reply_to": null,
  "encryption": { "scheme": "mls", "epoch": 7, "ciphertext": "base64..." },
  "attachments": [
    { "media_id": "01J8ZD...", "kind": "image" }
  ]
}
```

Ответ `201`:

```json
{ "message_id": "01J8ZB...", "chat_seq": 4211, "created_at": "2026-11-30T10:00:00.123Z" }
```

Повтор с тем же `client_msg_id` → `200` + тот же объект. Конфликт тела → `409 client_msg_id_conflict`.

### 7.2. `PATCH /messages/{id}`

```http
If-Match: "rev:3"
```

```json
{ "encryption": { "scheme": "mls", "epoch": 7, "ciphertext": "base64..." } }
```

```json
{ "message_id": "01J8ZB...", "revision": 4, "edited_at": "..." }
```

### 7.3. `GET /chats/{id}/messages?limit=50&before_seq=4211`

```json
{
  "data": [ { "message_id": "...", "chat_seq": 4210, "sender_id": "...", "type": "text", "encryption": {...}, "created_at": "..." } ],
  "next_cursor": "4200",
  "has_more": true
}
```

### 7.4. Реакции

Фактические пути MVP — с чатом в префиксе (см. §18.4), чтобы проверка членства была частью адреса:

```http
PUT    /v1/chats/{chat_id}/messages/{message_id}/reaction   { "emoji": "👍" }
DELETE /v1/chats/{chat_id}/messages/{message_id}/reaction
```

Идемпотентно; одна реакция на пользователя на сообщение (повторная `PUT` заменяет эмодзи). Ответ — `{ "reactions": [{ "emoji": "👍", "count": 3, "me": true }] }`.

---

## 8. Синхронизация

| Метод | Путь | Назначение |
|---|---|---|
| GET | `/sync` | инкрементальные события |
| GET | `/sync/snapshot` | снапшот состояния |
| POST | `/sync/ack` | подтвердить seq (если не через WS) |

### 8.1. `GET /sync?since_seq=1042&limit=500`

```json
{
  "events": [ { "event_id": "...", "seq": 1043, "type": "message.new", "payload": {...} } ],
  "has_more": true,
  "head_seq": 1100,
  "server_time": "2026-11-30T10:00:00Z"
}
```

`409 sync_gap` → `{ "snapshot_required": true }`.

### 8.2. `GET /sync/snapshot`

```json
{
  "snapshot_id": "01J8Z...",
  "head_seq": 1100,
  "chats": [ { "id": "...", "last_message": {...}, "unread_count": 2 } ],
  "users": [ { "id": "...", "display_name": "..." } ],
  "expires_at": "..."
}
```

---

## 9. Медиа и вложения

Сервер хранит только шифротекст. Ключ, nonce, имя файла, длительность и
миниатюра лежат внутри MLS-конверта (§12), поэтому метаданные не видны ни
хранилищу, ни администратору.

| Метод | Путь | Назначение |
|---|---|---|
| POST | `/v1/attachments/uploads` | начать загрузку |
| GET | `/v1/attachments/uploads/{id}` | какие чанки уже приняты (resume) |
| PUT | `/v1/attachments/uploads/{id}/chunks/{index}` | отправить чанк, `index` с 1 |
| POST | `/v1/attachments/uploads/{id}/complete` | собрать и проверить sha256 |
| DELETE | `/v1/attachments/uploads/{id}` | отменить и удалить чанки |
| GET | `/v1/attachments/{id}` | скачать шифротекст |

### 9.1. `POST /v1/attachments/uploads`

```json
{
  "chat_id": "01J8ZA...",
  "size": 5242880,
  "chunk_size": 4194304,
  "total_chunks": 2,
  "sha256": "base64 sha256 от шифротекста",
  "mime": "video/quicktime",
  "kind": "video"
}
```

`kind` — `image`, `video`, `voice`, `audio` или `document`. Лимиты по типу:
изображение 32 МиБ, видео 512 МиБ, голосовое 16 МиБ, аудио 64 МиБ,
документ 2 ГиБ. `chunk_size` — 64 КиБ…8 МиБ, `total_chunks` должен точно
соответствовать размеру. Чат только обычный: системный канал read-only.

```json
{ "upload_id": "01J8ZE...", "chunk_size": 4194304, "total_chunks": 2 }
```

### 9.2. `GET /v1/attachments/uploads/{id}`

```json
{
  "upload_id": "01J8ZE...", "status": "open", "size": 5242880,
  "chunk_size": 4194304, "total_chunks": 2, "received_chunks": [1],
  "mime": "video/quicktime", "kind": "video"
}
```

Клиент после обрыва спрашивает этот список и досылает только недостающие
чанки. `status` — `open`, `assembling`, `complete` или `aborted`.

### 9.3. `POST /v1/attachments/uploads/{id}/complete`

Сервер склеивает чанки, сверяет размер и sha256, удаляет копии чанков и
создаёт вложение. Повторный вызов идемпотентен: он возвращает тот же
`attachment_id`, поэтому потерянный ответ не приводит к повторной загрузке.

```json
{
  "attachment_id": "01J8ZF...", "size": 5242880,
  "sha256": "base64...", "mime": "video/quicktime", "kind": "video"
}
```

### 9.4. `GET /v1/attachments/{id}`

Отдаёт `application/octet-stream`, `Content-Length`, `ETag` и
`X-Content-SHA256`. Доступен только участнику чата, к которому привязана
загрузка; остальным — `403`. `If-None-Match` поддерживается. Идентификаторы
неизменяемы, поэтому ответ кэшируется как `private, max-age=31536000,
immutable`.

### 9.5. Формат шифротекста

Файл шифруется клиентом до загрузки: `NXMF` v1, заголовок 13 байт
(`magic`, версия, размер блока, число блоков), затем блоки
`uint32 длина + AES-256-GCM(nonce + ciphertext + tag)`. Nonce — 4-байтовый
префикс из MLS-конверта плюс номер блока. AAD — `nexus-media-v1|<media_id>`:
блоки нельзя переставить или подменить файлом из другого сообщения.
`sha256` в дескрипторе считается от шифротекста и проверяется получателем
после скачивания.

### 9.6. Дескриптор внутри MLS

Версия 2 полезной нагрузки — JSON:

```json
{
  "v": 2,
  "text": "подпись",
  "media": {
    "id": "uuid", "attachment": "01J8ZF...", "kind": "video_note",
    "name": "Видеосообщение.mov", "mime": "video/quicktime", "size": 5242880,
    "key": "base64 32 байта", "nonce": "base64 4 байта",
    "sha256": "base64 32 байта", "width": 480, "height": 480,
    "duration": 12.5, "waveform": [10, 50, 100], "thumb": "base64 JPEG"
  }
}
```

`thumb` ограничена 24 КиБ: вместе с остальным дескриптором она должна
поместиться в один MLS-конверт (лимит `payload` — 256 КиБ, шестнадцатеричное
кодирование удваивает размер). Версия 1 — обычная UTF-8 строка; клиент
читает оба формата.

## 10. Поддержка

| Метод | Путь | Назначение |
|---|---|---|
| GET | `/support/categories` | категории и SLA-ориентиры |
| POST | `/support/diagnostics` | запустить диагностику (шаги) |
| POST | `/support/diagnostics/{id}/answer` | ответить на шаг |
| POST | `/support/tickets` | создать тикет |
| GET | `/support/tickets` | мои тикеты |
| GET | `/support/tickets/{id}` | тикет + сообщения |
| POST | `/support/tickets/{id}/messages` | ответить |
| POST | `/support/tickets/{id}/close` | закрыть |
| POST | `/support/tickets/{id}/reopen` | переоткрыть |
| POST | `/support/tickets/{id}/csat` | оценка |
| POST | `/support/tickets/{id}/attachments` | вложение |

### 10.1. `POST /support/tickets`

```json
{
  "category": "notifications",
  "subject": "Не приходят push-уведомления",
  "description": "...",
  "diagnostics_id": "01J8ZF...",
  "consent": { "logs": true, "device_info": true, "message_metadata": false },
  "attachments": ["01J8ZD..."]
}
```

```json
{
  "ticket_id": "01J8ZG...",
  "number": "NX-2026-000123",
  "status": "open",
  "priority": "normal",
  "queue_position": 3,
  "estimated_first_response": "2026-11-30T14:00:00Z"
}
```

`estimated_first_response` рассчитывается по реальной загрузке очереди и рабочим часам, а не обещается константой.

---

## 11. Модерация и прозрачность

| Метод | Путь | Назначение |
|---|---|---|
| POST | `/reports` | пожаловаться |
| GET | `/moderation/cases/{id}` | статус кейса (свой) |
| POST | `/moderation/cases/{id}/appeal` | подать апелляцию |
| GET | `/moderation/appeals` | мои апелляции |
| GET | `/transparency/summary` | публичная статистика |
| GET | `/transparency/report/{period}` | отчёт |

### 11.1. `POST /reports`

```json
{
  "target_kind": "message",
  "target_id": "01J8ZB...",
  "reason": "spam",
  "details": "...",
  "evidence_media": ["01J8ZD..."]
}
```

Для E2EE-контента — только добровольно приложенная расшифровка/скриншот с явным согласием.

### 11.2. `POST /moderation/cases/{id}/appeal`

```json
{ "statement": "Это недоразумение, ...", "evidence": ["01J8ZD..."] }
```

Ответ: `202 Accepted` + `appeal_id`, статус `submitted`.

---

## 12. Официальный канал NEXUS

> **Что реально работает в Stage 5.** У каждого аккаунта есть один чат с
> официальным аккаунтом `nexus`. Чат создаётся при регистрации; для аккаунтов,
> созданных раньше, — по `GET /v1/system/chat`. Чат только для чтения: сообщения
> в нём пишет сервер, `POST /v1/chats/{id}/messages` отвечает
> `403 system_chat_readonly`. Рассылки ведутся только через административный
> контур с `X-Admin-Token`. Гарантии, каталог событий и ограничения базы —
> в [`docs/stage5/OFFICIAL_CHANNEL.md`](docs/stage5/OFFICIAL_CHANNEL.md).

| Метод | Путь | Назначение |
|---|---|---|
| GET | `/v1/system/chat` | открыть (и при первом обращении создать) свой канал |
| POST | `/v1/admin/broadcasts` | черновик рассылки |
| GET | `/v1/admin/broadcasts` | список рассылок |
| GET | `/v1/admin/broadcasts/{id}` | черновик: счёт получателей и превью карточки |
| POST | `/v1/admin/broadcasts/{id}/confirm` | отправить: требует `{"confirm": true}` |
| POST | `/v1/admin/broadcasts/{id}/cancel` | отменить до отправки |

```json
// GET /v1/system/chat → 200
{ "chat_id": "01J8ZB...", "user_id": "00000000000000000000000000",
  "username": "nexus", "verified": true }
```

```json
// GET /v1/admin/broadcasts/{id} → 200
{ "id": "01J8ZC...", "title": "NEXUS 0.2", "body": "Вышла новая версия.",
  "audience": "all", "status": "draft", "recipient_count": 1284,
  "delivered_count": 0, "created_at": "2026-12-05T09:00:00Z",
  "preview": { "kind": "announcement", "title": "NEXUS 0.2",
               "body": "Вышла новая версия.",
               "action": { "type": "link", "label": "Открыть ссылку",
                           "url": "https://nexus.chat/changelog" } } }
```

Сообщение официального канала отличается от обычного типом конверта:

```json
{ "message_id": "01J8ZD...", "chat_id": "01J8ZB...", "chat_seq": 3,
  "sender_id": "00000000000000000000000000", "type": "system_event",
  "payload": { "event_id": "01J8ZE...", "kind": "login_new_device",
               "title": "Новый вход в аккаунт", "body": "Выполнен вход с устройства...",
               "fields": [{ "label": "Устройство", "value": "iPhone 15" }],
               "action": { "type": "sessions", "label": "Проверить активные сеансы" },
               "created_at": "2026-12-05T09:00:00Z" },
  "created_at": "2026-12-05T09:00:00Z" }
```

`type: system_event` не расшифровывается: `payload` — открытый JSON, потому что
его автор сервер, а не устройство. Типы `action`: `sessions`, `security`,
`email`, `link`; неизвестный тип клиент не рисует кнопкой.

Новые коды ошибок:

| `code` | HTTP | Когда |
|---|---|---|
| `system_chat_readonly` | 403 | попытка отправить сообщение в канал |
| `system_account` | 403 | диалог с NEXUS, блокировка NEXUS |
| `confirmation_required` | 400 | подтверждение рассылки без `{"confirm": true}` |
| `already_queued` | 409 | повторное подтверждение той же рассылки |

---

## 13. Конфигурация

| Метод | Путь | Назначение |
|---|---|---|
| GET | `/config` | лимиты, фичи, версии |
| GET | `/healthz` | liveness (без auth, только внутренняя сеть) |
| GET | `/readyz` | readiness |

```json
{
  "protocol_version": 1,
  "min_supported_version": "1.0.0",
  "features": { "mls": true, "reactions": true, "channels": false },
  "limits": { "message_bytes": 262144, "attachment_bytes": 2147483648, "rate_per_min": 600 }
}
```

---

## 14. Коды ошибок (полный список MVP)

| `code` | HTTP | Когда |
|---|---|---|
| `invalid_request` | 400 | невалидные поля |
| `unauthorized` | 401 | нет/плохой токен |
| `token_expired` | 401 | access истёк |
| `token_reused` | 401 | повтор refresh |
| `forbidden` | 403 | нет прав |
| `not_found` | 404 | объект не существует |
| `already_member` | 409 | повторное добавление |
| `client_msg_id_conflict` | 409 | тот же id, другое тело |
| `revision_conflict` | 409 | устаревшая ревизия |
| `sync_gap` | 409 | нужен snapshot |
| `payload_too_large` | 413 | лимит |
| `unprocessable` | 422 | семантика |
| `rate_limited` | 429 | лимит |
| `account_restricted` | 403 | санкции |
| `internal` | 500 | ошибка |
| `unavailable` | 503 | деградация |

---

## 15. OpenAPI

Схема хранится в `api/openapi.yaml` и генерируется вручную/из аннотаций. CI проверяет:
- валидность OpenAPI 3.1;
- отсутствие breaking changes без мажорной версии (`oasdiff`);
- примеры запросов/ответов проходят валидацию.

---

## 16. WebSocket transport (delivery stream)

Commands stay on HTTPS. Events are pushed over one WebSocket per device.

### Handshake

1. `POST /v1/ws-ticket` (access token) → `{"ticket": "...", "expires_in": 60}`
2. `GET /v1/ws?ticket=<ticket>&since_seq=<n>` → `101 Switching Protocols`

The access token is **not** accepted in the query string: URLs land in proxy and
access logs. The ticket is single-use (burned in the same `UPDATE ... RETURNING`
that validates it) and expires after 60 seconds.

### Server → client frames

```json
{"type": "event", "event": {"event_id": "...", "seq": 12, "type": "message.new",
 "chat_id": "...", "payload": { ...MessagePayload... }, "created_at": "..."}}
{"type": "ready", "seq": 12, "head_seq": 14}
```

`seq` is per device, monotonic and gap-free. Backlog is replayed before `ready`
from `since_seq`; events are never written twice on one connection.

### Client → server frames

```json
{"type": "ack", "seq": 12}
```

The client must ACK only after the event has been applied and persisted. An
unacked event stays in `device_outbox` and is redelivered on the next
connection. If `since_seq` is older than the retained outbox range the server
reports `sync_gap`, and the client falls back to `GET /v1/chats/{id}/messages`.

### Delivery guarantee

`internal/poc/delivery.Dispatcher` claims outbox rows (`FOR UPDATE SKIP
LOCKED`), pushes them to the live connection and reschedules with exponential
backoff when the device is offline. `cmd/nexus-mvp` runs it; without it the
outbox only drains on reconnect.

### Read receipts

`POST /chats/{id}/read` takes `{"seq": <chat_seq>}` and advances
`read_state` for the user. Both directions are visible to clients:

| Marker | Meaning |
|---|---|
| `peer_delivered_seq` | highest `chat_seq` acknowledged by another member's device |
| `peer_read_seq` | highest `chat_seq` the other member actually opened |

A direct chat uses the peer's marker; a group uses the **slowest** member's, so
a second tick always means "everyone has it". The values are `0` when no
confirmation exists — the client must draw one tick, never two, in that case.
`chat.read` and `chat.delivered` events carry
`{"chat_id", "user_id", "seq", "read_at"|"delivered_at"}` and are fanned out to
every other live device in the chat, including the reader's own devices (so a
badge clears on the tablet when the phone reads). Acknowledgements are
idempotent: a repeated ACK produces no second event.

---

## 17. NEXUS FEED (публичная лента)

> **Граница.** Всё, что ниже, — **не** E2EE. Текст поста, медиа и связи лежат
> на сервере открытым текстом, потому что публичный пост читает человек без
> ключа. Ни один эндпоинт этого раздела не трогает MLS и не возвращает
> сообщения чатов. Подробности — [`docs/stage5/FEED.md`](docs/stage5/FEED.md).

| Метод | Путь | Назначение |
|---|---|---|
| GET | `/v1/feed/for-you?limit=20&cursor=` | рекомендательная лента |
| GET | `/v1/feed/following?sort=latest\|top&limit=20&cursor=` | только подписки |
| GET | `/v1/feed/bookmarks` | закладки |
| POST | `/v1/feed/posts` | создать пост, цитату или ответ |
| GET | `/v1/feed/posts/{id}` | один пост |
| PATCH | `/v1/feed/posts/{id}` | правка (только автор) |
| DELETE | `/v1/feed/posts/{id}` | удаление (soft) |
| POST/DELETE | `/v1/feed/posts/{id}/like` | лайк |
| POST/DELETE | `/v1/feed/posts/{id}/bookmark` | закладка |
| POST/DELETE | `/v1/feed/posts/{id}/repost` | репост |
| POST/DELETE | `/v1/feed/posts/{id}/pin` | закрепление |
| GET | `/v1/feed/posts/{id}/comments?before=&limit=` | ветка ответов |
| POST | `/v1/feed/posts/{id}/comments` | ответ |
| GET | `/v1/feed/users/{id}` | профиль автора |
| GET | `/v1/feed/users/{id}/posts` | посты автора |
| GET | `/v1/feed/users/{id}/followers` | подписчики |
| GET | `/v1/feed/users/{id}/following` | подписки |
| POST/DELETE | `/v1/feed/users/{id}/follow` | подписка на человека |
| GET | `/v1/feed/search?q=&type=` | поиск: `posts`, `users`, `channels`, `hashtags` |
| GET | `/v1/feed/trends` | тренды за 24 часа |
| GET | `/v1/feed/hashtags/{tag}` | лента по тегу |
| GET/PUT | `/v1/feed/preferences` | интересы, языки, рекомендации, автоплей |
| POST | `/v1/feed/feedback` | `not_interested`, `mute`, `report` |
| GET | `/v1/feed/notifications` | уведомления ленты |
| POST | `/v1/feed/notifications/read` | отметить прочитанными |
| POST | `/v1/feed/media` | загрузка файла (multipart) |
| GET | `/v1/feed/media/{id}` | отдача файла, **без авторизации** |
| GET | `/v1/feed/my-channels` | массив каналов владельца, администратора и подписчика, включая приватные и пустые |
| POST | `/v1/feed/channels` | создать канал |
| GET/PATCH | `/v1/feed/channels/{id}` | канал: чтение и правка |
| GET | `/v1/feed/channels/{id}/posts` | посты канала |
| POST/DELETE | `/v1/feed/channels/{id}/follow` | подписка на канал |

### Создание поста

```json
// POST /v1/feed/posts → 201
{ "client_post_id": "9f1c...", "body": "Текст до 4000 символов #nexus",
  "media_ids": ["01J8Z..."], "topics": ["tech"], "quote_of": "", "reply_to": "",
  "channel_id": "" }
```

`client_post_id` обязателен: повтор с тем же id возвращает тот же пост (200), а
не второй. Ответ — объект поста:

```json
{ "id": "01J8ZA...", "kind": "post", "body": "Текст...",
  "author": { "id": "01J8Z9...", "username": "alice", "display_name": "Alice", "verified": true },
  "channel": null,
  "media": [{ "id": "01J8Z...", "kind": "image", "url": "/v1/feed/media/01J8Z...",
              "width": 1600, "height": 900 }],
  "topics": ["tech"],
  "created_at": "2026-12-05T13:55:40.102299Z",
  "like_count": 0, "reply_count": 0, "repost_count": 0, "bookmark_count": 0,
  "liked": false, "bookmarked": false, "reposted": false, "pinned": false,
  "depth": 0,
  "reason": "Ваша тема: tech" }
```

`reason` заполняется только в лентах: это объяснение, почему пост здесь.
`repost_of` содержит цитату **одного** уровня — глубже сервер не разворачивает.

### Страницы

```json
{ "posts": [ ... ], "next_cursor": "djE6MjA6MTc2NDY2NjQwMzEwMjI5OTAwMA==",
  "has_more": true, "mode": "for-you", "sort": "latest" }
```

`next_cursor` — `base64url("v1:<offset>:<unixnano>")`. Снимок времени внутри
курсора держит страницы неподвижными. На последней странице поля нет.
Битый курсор — `400 invalid_cursor`.

### Коды ошибок FEED

| `code` | HTTP | Когда |
|---|---|---|
| `invalid_cursor` | 400 | курсор не разбирается |
| `invalid_query` | 400 | `q` короче 2 или длиннее 64 символов |
| `empty_post` | 400 | нет ни текста, ни медиа |
| `body_too_long` | 400 | текст длиннее 4000 |
| `too_many_media` | 400 | больше 4 вложений |
| `invalid_media` | 400 | чужой `media_id` или видео вместе с фото |
| `unsupported_media` | 415 | не JPEG/PNG/MP4 (SVG отклоняется) |
| `image_too_large` | 413 | больше 8 МиБ (видео — 64 МиБ) |
| `invalid_quote`, `invalid_repost` | 400 | цитата/репост самого себя или удалённого поста |
| `thread_too_deep` | 400 | ответ глубже третьего уровня |
| `channel_forbidden` | 403 | публикация в канал без админства |
| `private_channel` | 403 | подписка на приватный канал без приглашения |
| `handle_taken`, `handle_reserved` | 409 | `handle` канала занят или служебный |
| `invalid_handle`, `invalid_title`, `invalid_description` | 400 | поля канала |
| `invalid_tag` | 400 | хэштег не по формату `[a-z0-9_]{1,32}` |
| `invalid_target` | 400 | неизвестный объект обратной связи |
| `blocked` | 403 | действие между заблокировавшими друг друга |
| `account_blocked` | 403 | аккаунт не имеет права публиковать |
| `too_many_attempts` | 429 | лимит; в ответе `Retry-After` |

---

## 18. Реализовано в MVP: профиль, аватары, действия с сообщениями

Раздел фиксирует **фактический** контракт, который отдаёт `internal/mvp`. Пути здесь — источник истины для клиента; §2–§12 остаются проектной спецификацией.

### 18.1. Профиль

```http
GET   /v1/users/me
PATCH /v1/users/me
POST  /v1/users/me/avatar      (multipart/form-data, поле file)
DELETE /v1/users/me/avatar
```

`PATCH` частичный: любое подмножество `display_name`, `bio`, `username`, `avatar_media_id`. Явный `null` в `avatar_media_id` стирает фото; отсутствие ключа — не трогает.

```json
{ "display_name": "Алекс", "username": "alex", "bio": "тут" }
```

Ответ везде — объект пользователя:

```json
{
  "id": "01J8ZD...",
  "username": "alex",
  "display_name": "Алекс",
  "bio": "тут",
  "avatar_url": "/v1/feed/media/01J8ZE...",
  "created_at": "2026-11-02T09:00:00Z",
  "official": false,
  "verified": true,
  "blocked": false
}
```

`official` — системный аккаунт NEXUS: по нему клиент скрывает композер и
рисует серверные карточки. `verified` — галочка подтверждённого аккаунта;
ключ приходит только когда `true`. Это разные вещи: подтверждённый человек
не становится официальным каналом. Галочку выдаёт оператор командой
`cmd/nexus-verify`, каждый выдача и отзыв пишутся в `verification_grants`.

`avatar_url` — относительный путь к публичному эндпоинту медиа. Пустое поле означает «фото нет, рисуй инициалы». Аватар публичен по замыслу: тот же неизменяемый URL отдают лента, контакты и поиск.

Правила юзернейма: `^[a-z]{4,32}$` — только буквы. Зарезервированные имена отклоняются и в Go, и SQL-функцией `nexus_reserved_username()`. Лимит смены — 5 в сутки.

Ошибки:

| `code` | HTTP | Когда |
|---|---|---|
| `invalid_username` | 400 | не `^[a-z]{4,32}$` |
| `username_reserved` | 409 | служебное имя |
| `username_taken` | 409 | занято |
| `too_large` | 413 | аватар больше 4 МиБ |
| `unsupported_media` | 415 | не JPEG/PNG или битый заголовок |
| `image_too_large` | 400 | больше 16 Мп |
| `too_many_attempts` | 429 | больше 10 смен в час |

### 18.2. Настройки чата (личные для участника)

```http
PATCH /v1/chats/{chat_id}
{ "pinned": true, "muted_until": "2026-12-07T09:00:00Z" }
```

Оба поля необязательные, хотя бы одно должно присутствовать. `pinned: false` снимает закрепление. `muted_until: null` снимает мьют; дата должна быть в будущем (допуск — минута). Настройки **не разделяются** с собеседником: это взгляд вызывающего на список чатов.

Ответ — объект чата с `pinned` и `muted_until`. `GET /v1/chats` отдаёт закреплённые первыми.

### 18.3. Сообщения

```http
POST   /v1/chats/{chat_id}/messages
PATCH  /v1/chats/{chat_id}/messages/{message_id}
DELETE /v1/chats/{chat_id}/messages/{message_id}
```

Отправка принимает необязательный `reply_to` — id сообщения **того же чата**, не удалённого. Чужой чат или tombstone → `400 invalid_reply`.

Редактирование заменяет конверт той же строки:

```json
{ "payload": { "scheme": "mls", "epoch": 7, "ciphertext": "base64..." } }
```

Ограничения: только автор, только `type = mls_application` (переписывать commit нельзя — сломается состояние группы), только не удалённое сообщение, payload ≤ 256 КиБ. В ответе — сообщение с `edited_at`; счётчик правок растёт, история ревизий не хранится.

Удаление — мягкое: строка остаётся tombstone'ом с `deleted_at`, payload не стирается физически, чтобы гонка «правка против удаления» не воскресила сообщение. Повторное удаление → `204`. Удалять может только автор.

| `code` | HTTP | Когда |
|---|---|---|
| `invalid_reply` | 400 | `reply_to` из другого чата или удалён |
| `invalid_payload` | 400 | пусто или больше 256 КиБ |
| `invalid_type` | 400 | не `mls_application` |
| `message_deleted` | 409 | править tombstone |
| `system_chat_readonly` | 403 | чат NEXUS только для чтения |
| `forbidden` | 403 | не автор |

### 18.4. Реакции

```http
PUT    /v1/chats/{chat_id}/messages/{message_id}/reaction   { "emoji": "👍" }
DELETE /v1/chats/{chat_id}/messages/{message_id}/reaction
```

Одна реакция на пользователя на сообщение. `PUT` с другим эмодзи **переносит** реакцию, а не добавляет вторую. Эмодзи — 1–16 символов. Удаление несуществующей реакции не ошибка: ответ всё равно `200` с актуальным списком, но события в WebSocket не будет.

```json
{ "reactions": [ { "emoji": "👍", "count": 3, "me": true } ] }
```

Реакции приходят вложенными в `Message.reactions` при чтении истории, так что отдельный запрос на отрисовку не нужен.

### 18.5. Realtime-события

Всё уходит через существующий fan-out `device_outbox`, кроме устройства-инициатора.

| Тип | Payload | Когда |
|---|---|---|
| `message.edited` | объект сообщения целиком | после успешной правки |
| `message.deleted` | `{ message_id, chat_id, deleted_at }` | после удаления |
| `message.reaction` | `{ chat_id, message_id, user_id, emoji, previous, action }` | `action` = `set` или `remove` |

`previous` — эмодзи, который стоял до операции. Без него клиент не может уменьшить правильный чип: `set` может быть переносом с ❤️ на 👍, а не добавлением. Клиенты обязаны применять ту же свёртку чипов локально и по событию, иначе счётчики разъедутся.

### 18.6. Что из этого не работает в системном чате

Чат NEXUS (`type = 'system'`) только для чтения: правка, удаление и реакции возвращают `403 system_chat_readonly`. Закрепление и мьют при этом разрешены — это личные настройки списка.

---

## 19. Группы

Группа — это обычная MLS-группа: сервер хранит ростер и конверты, ключи живут
на устройствах. Поэтому создание чата и настройка шифрования разведены:
При регистрации «Избранное» создаётся в одной транзакции с аккаунтом. Для прежних аккаунтов чат появляется при первом запросе `GET /v1/chats`. В списке он идёт первым даже после открепления. Удалить сам чат нельзя.

`POST /v1/chats/saved` принимает пустой объект и возвращает 200 с чатом «Избранное» текущего аккаунта. Повторный запрос возвращает тот же ID. В ответе и списке чатов поле `saved: true` отличает этот чат от обычной MLS-группы с произвольным названием. Состав фиксирован, смена названия и выход запрещены. Требуется миграция 0023. Новые заметки используют внутри ciphertext_hex формат NXSV01 с ключом, восстанавливаемым из ключа аккаунта. Сервер не получает текст или ключи. Обычная MLS-переписка не меняется.

`POST /v1/chats/group` делает строку чата и ростер, а устройство создателя
потом добавляет участников коммитами — по одному на человека, потому что
`add_member` двигает epoch и коммиты должны доехать по порядку.

```http
POST   /v1/chats/group                      {title, member_ids[]}
GET    /v1/chats/{id}/members
POST   /v1/chats/{id}/members               {user_id, commit?, welcome?}
POST   /v1/chats/{id}/members/{user_id}/remove   {commit?}
DELETE /v1/chats/{id}                       {commit?}
PATCH  /v1/chats/{id}                       {title?}   (в дополнение к pinned/muted_until)
```

### 19.1. Создание

```json
{ "title": "Пятница", "member_ids": ["01J8...", "01J8..."] }
```

`title` — 1…64 символа после trim. `member_ids` — до 31 человека (лимит группы
32 вместе с создателем), дубликаты и собственный id отбрасываются, служебный
аккаунт NEXUS добавить нельзя. Заблокировавший или заблокированный участник —
`403 blocked`. Создатель получает роль `owner`, остальные — `member`.

Группа без участников разрешена: люди добавляются позже.

Ответ — объект чата с `member_count` и `my_role`.

### 19.2. Ростер

```json
{
  "data": [
    { "user_id": "01J8...", "username": "alice", "display_name": "Алиса",
      "avatar_url": "/v1/feed/media/01J9...", "role": "owner", "verified": true,
      "joined_at": "2026-12-06T10:00:00Z", "device_ids": ["01J8DEV..."] }
  ]
}
```

`device_ids` — устройства участника. Они нужны клиенту, чтобы превратить
«удалить человека» в «удалить его MLS-листья»: лист адресуется идентичностью
устройства, а не пользователем. `verified` — та же галочка, что в профиле;
ключ приходит только когда `true`. Она нужна ростерам и подписям авторов в
группе: без неё клиент показал бы галочку в шапке чата и потерял бы её в
цитате сообщения.

### 19.3. Добавление

`commit` и `welcome` — base64 из `nexus_add_member`. Сервер вставляет строку
ростера и отправляет коммит участникам одним действием: строка без welcome
означала бы человека, который видит чат и не может его прочитать.

Только `owner` и `admin`. Повторное добавление — `409 already_member`,
переполнение — `409 too_many_members`, не группа — `400 not_a_group`.

### 19.4. Удаление и выход

`POST .../remove` с пустым телом — удалить человека, `DELETE /v1/chats/{id}` —
выйти самому. Клиент присылает коммит на каждый лист отдельными сообщениями
`mls_commit` до закрытия ростера: после закрытия он уже не имеет права писать.

Правила:

| Ситуация | Что происходит |
|---|---|
| Владелец уходит, в группе есть люди | роль `owner` переходит самому «старому» участнику |
| Уходит последний | чат помечается `deleted_at` |
| Удаляют владельца | `409 owner_must_transfer` — сначала передайте группу |
| Удаление в диалоге | `400 not_a_group`; для диалога есть `DELETE /v1/chats/{id}` |

`DELETE /v1/chats/{id}` для диалога закрывает строку ростера только у
вызывающего: у собеседника переписка остаётся. Повторное сообщение от любого
из двоих создаст новый чат с новым MLS-групповым состоянием.

### 19.5. Realtime

Изменение состава рассылается событием `chat.members`:

```json
{ "chat_id": "01J8...", "user_id": "01J8...", "action": "added" }
```

`action` — `added` или `removed`. Клиент по нему обновляет список чатов и
счётчик участников; сам ростер запрашивается отдельно, когда его экран открыт.

### 19.6. Стикеры

Отдельного типа на сервере нет: стикер — это `image`-вложение, а признак
«стикер» лежит внутри MLS-конверта (`NXMediaKind.sticker`). Поэтому сервер не
знает, что человек отправил стикер, и не может отличить его от фото — что для
сквозного шифрования правильно.

### Приглашения в приватные каналы

После миграции 0024 владелец приватного канала может создать одноразовый код через `POST /v1/feed/channels/{id}/invite`. Ответ 201 содержит поле `code`. Действует один код на канал, не дольше 24 часов. Новый код отменяет предыдущий. В БД хранится только хеш. Отзыв через `DELETE /v1/feed/channels/{id}/invite` возвращает 204. Переход канала в публичный режим также отменяет код.

Для вступления клиент отправляет `POST /v1/feed/channel-invites/join` с телом `{"code":"…"}`. Ответ 200 содержит профиль канала. Код погашается в той же операции, что и подписка. Недоступный код даёт 404. При потере ответа клиент может повторно запросить `GET /v1/feed/my-channels`. Приглашение не выдаёт прав публикации. Комментарии доступны у публичных каналов.
