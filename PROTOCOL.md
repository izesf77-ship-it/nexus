# NEXUS — Protocol Specification

**Версия протокола:** `1` (draft)
**Дата:** 2026-11-30
**Статус:** черновик для реализации Stage 2. Изменения — только через версионирование.
**Связанные документы:** `ARCHITECTURE.md`, `API.md`, `DATABASE.md`, `SECURITY.md`

---

## 1. Обзор

NEXUS использует **два канала**:

| Канал | Транспорт | Назначение |
|---|---|---|
| Command API | HTTPS/1.1 + HTTP/2, JSON (Protobuf — опция) | команды: отправить, создать, изменить, получить |
| Event Stream | WSS (WebSocket over TLS) | серверные события: новые сообщения, изменения, статусы |

Оба канала аутентифицируются одним и тем же access-токеном. Никакого MTProto, TL-схем, `auth_key` handshake — только TLS + токен.

**Базовый URL:** `https://api.nexus.chat/v1`
**WS URL:** `wss://api.nexus.chat/v1/ws`
**Заголовки:**

```
Authorization: Bearer <access_token>
X-Device-Id: <device_id>
X-Client-Version: ios/1.2.3+456
X-Request-Id: <uuidv7>          # для трассировки; сервер возвращает тот же
Accept-Language: ru
```

---

## 2. Принципы

1. **Идемпотентность.** Любая мутирующая команда имеет `client_msg_id`/`Idempotency-Key`; повтор возвращает тот же результат.
2. **Монотонный `seq` на устройство.** Каждое устройство имеет свою последовательность событий; разрывы означают потерю — клиент обязан догнать.
3. **At-least-once.** Сервер может доставить событие дважды; клиент дедуплицирует по `event_id`.
4. **Порядок в чате.** Серверный `seq` сообщения в чате определяет порядок отображения; клиентский порядок — только оптимистичный.
5. **Обратная совместимость.** Новые поля — опциональные; удаление полей — только в мажорной версии.
6. **Ошибки — машиночитаемые.** RFC 9457 `application/problem+json` + стабильный `code`.

---

## 3. Идентификаторы

| Сущность | Формат | Пример | Примечание |
|---|---|---|---|
| Пользователь | ULID (26) | `01J8Z9K3M4N5P6Q7R8S9T0V1W2` | не телефон, не username — внутренний id |
| Устройство | ULID | `01J8Z9...` | выдаётся сервером при регистрации/линковке |
| Чат | ULID | `01J8ZA...` | |
| Сообщение | ULID | `01J8ZB...` | глобально уникально, монотонно по времени создания |
| Событие | ULID | `01J8ZC...` | `event_id` для дедупликации |
| `client_msg_id` | UUIDv7 (клиент) | `018f3c...` | идемпотентность отправки |
| `seq` | uint64 | `1042` | на устройство; в чате — `chat_seq` |
| Медиа | ULID | `01J8ZD...` | |

**ULID vs UUIDv7.** Оба монотонны; ULID выбран из-за компактного строкового представления (26 символов, Crockford base32) и лексикографической сортировки. Генерация — на сервере, кроме `client_msg_id`.

---

## 4. Аутентификация

### 4.1. Токены

- `access_token` — opaque, 32 случайных байта, base64url; живёт **15 минут**; хранится в БД как SHA-256; в токене зашиты `user_id`, `device_id`, `session_id`, `scopes`.
- `refresh_token` — opaque, 32 байта; живёт **60 дней**; одноразовый, при использовании ротируется; повторное использование старого = компрометация → отзыв всей сессии (reuse detection).
- Сессия = `session_id`; устройство может иметь несколько сессий (например, после переустановки), но активная — одна.

### 4.2. Регистрация

Три пути (feature flag):

1. **Passkey (WebAuthn)** — основной. `POST /v1/auth/passkey/register/options` → `POST /v1/auth/passkey/register/verify`.
2. **Email OTP** — `POST /v1/auth/otp/start {channel:"email", value}` → `POST /v1/auth/otp/verify {challenge_id, code}`.
3. **Phone OTP** — аналогично, с SMS-провайдером (опционально, по регионам).

После верификации: создаётся `user` + `device` + `session`; клиент обязан опубликовать ключи (`PUT /v1/keys/devices/{device_id}`) в течение 24 часов, иначе чаты не создаются.

### 4.3. Вход с нового устройства

- Пароль/OTP + подтверждение с существующего устройства (если оно есть): push с `link_request`, подтверждение по коду.
- Если устройств нет (потеря телефона) — recovery: recovery key (32 байта, показан при регистрации) или email-код + задержка 24 часа (anti-takeover).

### 4.4. Завершение сессий

`DELETE /v1/sessions/{id}` — отзывает refresh, инвалидирует access (через `session_revoked_at` в кэше), закрывает WS, удаляет устройство из MLS-групп (клиентски инициированный commit).

---

## 5. Event Stream (WebSocket)

### 5.1. Подключение

```
GET wss://api.nexus.chat/v1/ws
Authorization: Bearer <token>
X-Device-Id: <device_id>
```

Сервер проверяет токен, устройство, версию протокола. При несовместимости — `426 Upgrade Required` с `min_version`.

### 5.2. Кадры

Все кадры — JSON-объекты с полем `op`. Бинарные кадры (Protobuf) — при `Sec-WebSocket-Protocol: nexus.pb`.

**Клиент → сервер:**

```json
{"op":"hello","last_seq":1042,"client_version":"ios/1.2.3+456"}
{"op":"ack","seq":1043}
{"op":"ping","ts":1730000000123}
{"op":"typing","chat_id":"01J8ZA...","action":"typing"}
{"op":"presence","state":"active"}
```

**Сервер → клиент:**

```json
{"op":"ready","head_seq":1042,"server_time":1730000000123,"features":["mls","reactions"]}
{"op":"event","event":{"event_id":"01J8ZC...","seq":1043,"type":"message.new","ts":1730000000456,"chat_id":"01J8ZA...","payload":{...}}}
{"op":"sync","events":[...],"has_more":true,"head_seq":1100}
{"op":"ack","seq":1043}
{"op":"pong","ts":1730000000123}
{"op":"error","code":"rate_limited","message":"...","retry_after_ms":1500}
```

### 5.3. Правила

- После `hello` сервер обязан либо прислать `ready` (если `last_seq` актуален), либо `sync` и затем `ready`.
- Клиент подтверждает `ack` только после **применения** события к локальной БД (транзакционно).
- Сервер хранит неподтверждённые события и повторяет их при reconnect.
- `ping/pong` каждые 30 с; таймаут 90 с → reconnect с экспоненциальным backoff (1s, 2s, 4s… max 60s, jitter).
- Один пользователь может иметь несколько WS (несколько устройств); события у каждого свои (по `seq` устройства).

### 5.4. Догон (catch-up)

При `hello` с `last_seq` < `head_seq`:

1. Сервер отдаёт `sync` батчами по 500 событий (лимит 1 МБ на кадр).
2. Если событий больше 10 000 или разрыв > 7 дней — сервер предлагает **snapshot**:
   ```json
   {"op":"snapshot_required","snapshot_id":"...","reason":"gap_too_large"}
   ```
3. Клиент: `GET /v1/sync/snapshot?snapshot_id=...` → полный снапшот диалогов/чатов (без сообщений) → затем инкрементальные события.
4. После применения — `ack(head_seq)`.

**Гарантия:** ни одно событие не теряется, пока оно есть в `device_outbox` (retention 30 дней). После — только снапшот + история по запросу.

---

## 6. События

### 6.1. Формат

```json
{
  "event_id": "01J8ZC...",
  "seq": 1043,
  "type": "message.new",
  "ts": 1730000000456,
  "chat_id": "01J8ZA...",
  "payload": { }
}
```

`payload` зависит от `type`; для E2EE-событий содержит только конверт.

### 6.2. Типы событий (MVP)

| `type` | Payload | Когда |
|---|---|---|
| `message.new` | `message` (см. 6.3) | новое сообщение |
| `message.edited` | `message_id`, `revision`, `ciphertext`, `edited_at` | редактирование |
| `message.deleted` | `message_id`, `reason` | удаление (tombstone) |
| `message.read` | `chat_id`, `user_id`, `up_to_message_id` | прочтение |
| `reaction.added` / `.removed` | `message_id`, `user_id`, `emoji` | реакция |
| `typing` | `chat_id`, `user_id`, `action` | эфемерное, не сохраняется |
| `presence.changed` | `user_id`, `state`, `last_seen` | по настройкам приватности |
| `chat.created` / `.updated` / `.member_added` / `.member_removed` | объект чата/участник | изменения чата |
| `device.linked` / `.revoked` | `device` | устройства |
| `sync.gap` | `expected_seq`, `received_seq` | сигнал клиенту (см. 7.3) |
| `support.ticket.updated` | `ticket` | поддержка |
| `moderation.case.updated` | `case` | модерация/апелляция |

### 6.3. Сообщение (payload)

```json
{
  "message_id": "01J8ZB...",
  "chat_id": "01J8ZA...",
  "chat_seq": 4211,
  "sender_id": "01J8Z9...",
  "sender_device_id": "01J8Z8...",
  "client_msg_id": "018f3c...",
  "type": "text",
  "created_at": "2026-11-30T10:00:00.123Z",
  "edited_at": null,
  "reply_to": "01J8Z0...",
  "thread_root": null,
  "encryption": {
    "scheme": "mls",
    "epoch": 7,
    "ciphertext": "base64...",
    "content_type": "application/vnd.nexus.mls+mls"
  },
  "attachments": [
    {"media_id":"01J8ZD...","kind":"image","size":123456,"sha256":"...","enc":"aes-256-gcm","key":"base64...","nonce":"base64..."}
  ],
  "meta": {"edit_count":0}
}
```

**Важно:** поле `encryption.ciphertext` — единственное место, где лежит содержимое E2EE-сообщения. Сервер не интерпретирует байты. Поля `attachments.key/nonce` тоже зашифрованы внутри MLS-конверта в реальной реализации; в JSON они показаны для наглядности — на проводе это часть ciphertext.

> **Что реально работает в Stage 5.** Тип конверта — `mls_application` или
> `mls_commit`, а шифротекст лежит в `payload.ciphertext_hex`; поля
> `encryption`, `attachments` и `meta` из примера выше в коде отсутствуют.
> Третий тип, `system_event`, приходит только из официального канала: его
> `payload` — открытый JSON карточки, потому что автором текста является
> сервер, а не устройство. Форма обоих конвертов — в
> [`API.md`](API.md) §12, гарантии канала — в
> [`docs/stage5/OFFICIAL_CHANNEL.md`](docs/stage5/OFFICIAL_CHANNEL.md).

### 6.4. Порядок и дубликаты

- `chat_seq` — монотонный номер в чате; клиент сортирует по нему.
- `event.seq` — монотонный номер в устройстве; клиент применяет строго по возрастанию, дедуплицирует по `event_id`.
- Если пришло `seq` > ожидаемого — клиент не применяет, шлёт `hello`/`sync` (см. 7.3).

---

## 7. Синхронизация

### 7.1. Модель

- **Источник истины** — PostgreSQL (сервер) и локальная БД (клиент).
- **Журнал событий** — `device_outbox(device_id, seq, event_id, type, payload, created_at)`.
- **Курсор** — `devices.last_acked_seq`.

### 7.2. Инкрементальный sync

`GET /v1/sync?since_seq=1042&limit=500`

```json
{
  "events": [ { "event_id": "...", "seq": 1043, "type": "message.new", "payload": {...} } ],
  "has_more": true,
  "head_seq": 1100,
  "server_time": "2026-11-30T10:00:00Z"
}
```

- `since_seq` — последний применённый `seq`; сервер отдаёт `> since_seq`.
- Если `since_seq` < `min_available_seq` (retention истёк) → `409 sync_gap` с `snapshot_required: true`.
- Пагинация — по `has_more`, не по offset.

### 7.3. Обнаружение разрыва

Клиент хранит `expected_seq = last_applied_seq + 1`. Если пришло `seq > expected_seq`:

1. Не применять событие.
2. Отправить `{"op":"hello","last_seq":last_applied_seq}`.
3. Сервер отдаёт `sync` с пропущенными.
4. Если сервер вернул `sync_gap` — снапшот.

Это защищает от «дыр» при reconnect и от потери событий при переключении сетей.

### 7.4. Идемпотентность отправки

`POST /v1/chats/{chat_id}/messages` c `client_msg_id`:

- Первый раз → `201 Created` + сообщение.
- Повтор с тем же `client_msg_id` и тем же телом → `200 OK` + то же сообщение (без дубля).
- Повтор с тем же `client_msg_id`, но другим телом → `409 client_msg_id_conflict`.

Уникальный индекс: `UNIQUE (sender_device_id, client_msg_id)`.

---

## 8. Команды (REST, семантика)

Полный список — в `API.md`. Здесь — ключевые правила.

### 8.1. Отправка сообщения

```http
POST /v1/chats/{chat_id}/messages
Idempotency-Key: 018f3c...
Content-Type: application/json

{
  "client_msg_id": "018f3c...",
  "type": "text",
  "reply_to": null,
  "encryption": {"scheme":"mls","epoch":7,"ciphertext":"..."},
  "attachments": []
}
```

Ответ:

```json
{
  "message_id": "01J8ZB...",
  "chat_seq": 4211,
  "created_at": "2026-11-30T10:00:00.123Z",
  "status": "sent"
}
```

### 8.2. Редактирование

`PATCH /v1/messages/{message_id}` с новым `ciphertext` и `expected_revision` (optimistic concurrency). Ответ содержит `revision`; при конфликте — `409 revision_conflict`.

### 8.3. Удаление

`DELETE /v1/messages/{message_id}?for_everyone=true` — tombstone; для себя — `for_everyone=false` (локальное скрытие, событие `message.deleted` с `scope:"self"`).

### 8.4. Прочтение

`POST /v1/chats/{chat_id}/read` `{ "up_to_message_id": "..." }` — обновляет `read_state`, генерирует `message.read` события (по настройкам приватности). Read receipts — **не E2EE** (сервер должен знать для unread counts и push); это осознанный компромисс, зафиксирован в THREAT_MODEL.md.

### 8.5. Черновики

`PUT /v1/chats/{chat_id}/draft` `{ "ciphertext": "...", "updated_at": ... }` — сервер хранит непрозрачный блоб (для синхронизации между устройствами), TTL 30 дней.

---

## 9. E2EE-конверт

### 9.1. Схема MLS

- Каждое устройство — leaf в MLS-группе чата.
- 1:1 чат = MLS-группа из 2+ листьев (по числу устройств).
- Группа = MLS-группа; канал (публичный) — отдельный режим (sender keys / ключ канала), не MLS.
- Сервер хранит и пересылает: `KeyPackage` (публичный), `Welcome`, `Commit`, `Application` (шифротекст).
- Сервер **не** хранит `GroupInfo`/секреты эпох; только маршрутизирует.

### 9.2. Управляющие сообщения

`type` в конверте:

| `content_type` | Назначение | Отображается |
|---|---|---|
| `application` | обычное сообщение | да |
| `proposal` | add/remove/update leaf | нет |
| `commit` | смена эпохи | нет |
| `welcome` | добавление устройства | нет |

Управляющие сообщения доставляются как обычные события, но клиент их не рендерит; они нужны для поддержания группы.

### 9.3. Вложения

1. Клиент генерирует `file_key` (32 байта) и 4-байтовый префикс nonce.
2. Шифрует файл потоково: `NXMF` v1, блоки по 1 МиБ, AES-256-GCM,
   nonce = префикс + номер блока, AAD = `nexus-media-v1|<media_id>`.
   `sha256` считается от шифротекста.
3. Загружает шифротекст чанками по 4 МиБ; сервер принимает `PUT` с
   `index` с 1, умеет отдавать список принятых чанков и склеивает их
   только после проверки размера и sha256.
4. В MLS-сообщении передаёт версию 2:
   `{v:2, text, media:{id, attachment, kind, name, mime, size, key, nonce,
   sha256, width, height, duration, waveform, thumb}}`.
5. Получатель скачивает, проверяет sha256, расшифровывает и кэширует
   открытый файл только у себя.

Сервер видит `attachment_id`, размер шифротекста, `mime` и `kind`; имя
файла, ключ, длительность и миниатюра остаются внутри MLS-конверта.
Версия 1 полезной нагрузки — обычная UTF-8 строка, клиент поддерживает
оба формата.

### 9.4. Верификация устройств

- Safety number: SHA-256 от отсортированных identity-ключей устройств; отображается блоками по 5 цифр.
- QR-верификация: сканирование кода с другого устройства → подпись challenge.
- При добавлении нового устройства в группу — все участники видят «участник добавлен» и могут проверить.

### 9.5. Восстановление

- **Key backup:** мастер-ключ (32 байта) шифрует экспорт MLS-состояния/ключей; хранится на сервере в зашифрованном виде (сервер не знает пароль) или в iCloud/Google Backup (E2EE).
- **Recovery key:** 32 байта, показывается при регистрации; позволяет восстановить backup на новом устройстве.
- **Потеря всех устройств и recovery key** = потеря истории E2EE. Это честно сообщается в UI; сервер не может помочь.

---

## 10. Версионирование

- Путь `/v1` — мажорная версия API.
- `X-Nexus-Protocol: 1` — версия протокола (может отличаться от API).
- `GET /v1/config` возвращает `min_supported_version`, `features`, `limits`.
- Депрекация: минимум 6 месяцев, `Sunset`-заголовок, e-mail/уведомление разработчикам.
- Новые поля — опциональные; клиент игнорирует неизвестные.
- Удаление поля — только в `/v2`.

**Правило:** сервер обязан работать со старыми клиентами в пределах `min_supported_version`; клиент обязан корректно работать при появлении новых полей.

---

## 11. Ошибки

Формат (RFC 9457):

```json
{
  "type": "https://docs.nexus.chat/errors/rate_limited",
  "title": "Too many requests",
  "status": 429,
  "code": "rate_limited",
  "detail": "Retry after 1.5s",
  "request_id": "01J8Z...",
  "retryable": true,
  "retry_after_ms": 1500
}
```

| HTTP | `code` | Значение |
|---|---|---|
| 400 | `invalid_request` | неверные поля |
| 401 | `unauthorized` | нет/просрочен токен |
| 403 | `forbidden` | нет прав |
| 404 | `not_found` | объект не найден |
| 409 | `client_msg_id_conflict`, `revision_conflict`, `sync_gap` | конфликт |
| 413 | `payload_too_large` | лимит тела/файла |
| 422 | `unprocessable` | семантическая ошибка |
| 429 | `rate_limited` | лимит |
| 500 | `internal` | ошибка сервера |
| 503 | `unavailable` | деградация/обслуживание |

**Правило:** клиент ретраит только `retryable:true` и только с idempotency-ключом.

---

## 12. Лимиты (MVP)

| Что | Лимит |
|---|---|
| Тело запроса | 1 МБ (JSON), 5 МБ (multipart small) |
| Сообщение | 64 КБ ciphertext |
| Вложение | 2 ГБ (multipart), 100 МБ (single) |
| Частота сообщений | 30/мин на пользователя, 5/сек в чат |
| Частота API | 600/мин на устройство |
| WS-соединений | 5 на пользователя |
| `sync` батч | 500 событий / 1 МБ |
| Черновик | 64 КБ |
| Тикет | 10 открытых на пользователя |

Лимиты — конфигурируемые, возвращаются в `GET /v1/config` и в заголовках `RateLimit-*`.

---

## 13. Приватность и метаданные (сводка)

| Данные | Видит сервер | Защита |
|---|---|---|
| Текст сообщения | нет (E2EE) | MLS |
| Вложение | нет (шифротекст) | AES-256-GCM + MLS-ключ |
| Кто с кем переписывается | да (маршрутизация) | минимизация, retention |
| Время отправки | да | точность до секунды в API |
| Прочтение | да (для unread/push) | можно отключить в настройках (тогда unread — локально) |
| Онлайн-статус | да (грубо) | настройки приватности |
| IP-адрес | да (в логах — маскируется) | retention 7 дней, хеш для антифрода |
| Контакты | нет (не загружаются целиком) | поиск по username/хешу телефона |

---

## 14. Тестирование протокола

Обязательные тесты (Stage 2):

1. Повтор `POST` с тем же `client_msg_id` → одно сообщение.
2. Разрыв `seq` (потеря кадра) → `hello` → `sync` → восстановление.
3. Reconnect с `last_seq` в прошлом → батчи → `ack`.
4. `last_seq` старше retention → `sync_gap` → snapshot.
5. Два устройства одного пользователя → оба получают событие, `seq` независимы.
6. Отправка при offline → событие в outbox → доставка после reconnect.
7. Просроченный access → refresh → повтор.
8. Rate limit → 429 с `retry_after_ms`.
9. Редактирование с устаревшей ревизией → 409.
10. E2EE: добавление устройства в группу → welcome → расшифровка истории (по политике).

---

## 15. Открытые вопросы (ADR-pending)

- **ADR-0004:** генерация `chat_seq` — `UPDATE chats SET last_seq=last_seq+1 RETURNING` (просто, но hotspot) vs отдельная sequence на чат (быстрее, но DDL на чат) vs snowflake-подобный (без строгой монотонности). Нужен бенчмарк.
- **ADR-0010:** read receipts — plaintext (просто) vs E2EE (приватнее, но unread counts локально). Решение влияет на UX и push.
- **ADR-0011:** каналы — MLS для малых, sender keys для больших; порог переключения.
- **ADR-0012:** хранение истории E2EE — только на устройствах + backup vs серверный шифрованный архив (риск для приватности).
