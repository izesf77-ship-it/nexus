# NEXUS — Архитектура

**Версия:** 0.1 (Stage 1)
**Дата:** 2026-11-30
**Статус:** предложение к обсуждению; решения, требующие прототипа, помечены `ADR-pending`.
**Связанные документы:** `RESEARCH.md`, `PROTOCOL.md`, `DATABASE.md`, `API.md`, `SECURITY.md`, `THREAT_MODEL.md`, `INFRASTRUCTURE.md`, `ROADMAP.md`, `docs/adr/`

---

## 1. Цели и ограничения

### 1.1. Продуктовые цели (MVP)

- Личные чаты с надёжной доставкой, реакциями, ответами, редактированием, вложениями.
- Мультиустройство: телефон + планшет/десктоп, синхронизация истории и статусов.
- E2EE для личных чатов и групп (MLS), с явной моделью доверия и восстановления.
- Push-уведомления с защитой содержимого.
- Встроенная поддержка: тикеты, диагностика, живые операторы, апелляции, прозрачность.

### 1.2. Нефункциональные требования (реалистичные для старта)

| Параметр | Цель MVP | Как проверяем |
|---|---|---|
| p95 доставки online→online | ≤ 300 мс в одном регионе | нагрузочный тест, метрика `ws_delivery_latency` |
| p95 отправки сообщения (API) | ≤ 150 мс | `http_request_duration` |
| Доступность | 99,5% (один VPS, окно обслуживания) | uptime-мониторинг |
| Ёмкость | 50k MAU, 5k одновременных WS на одном узле | k6/`loadtest` |
| Хранение | 100 GB медиа на старте, рост линейный | S3-метрики |
| Восстановление | RPO ≤ 5 мин, RTO ≤ 1 ч | учения по restore |
| Бюджет | ≤ €150/мес инфраструктуры до 50k MAU | счета |

### 1.3. Жёсткие ограничения

1. **Свой протокол.** Никакого MTProto/TL, никаких зависимостей от серверов Telegram.
2. **Лицензионная чистота.** В продукт не попадает GPL/AGPL-код (см. `LICENSES.md`).
3. **Никакой самодельной криптографии.** Только OpenMLS (MIT) / vodozemac (Apache-2.0).
4. **Никакой преждевременной распределённости.** Один узел, PostgreSQL, без Kafka/Cassandra.
5. **Сервер не видит открытый текст** E2EE-сообщений.

---

## 2. Принципы

1. **Модульный монолит.** Один бинарник `nexusd`, 12 модулей с явными интерфейсами. Границы — Go-пакеты и интерфейсы, а не сеть. Выделение в сервис — только по измеренной необходимости.
2. **Транзакция — единица правды.** Запись сообщения, запись события в outbox и обновление диалога происходят в одной транзакции PostgreSQL. Никаких «сначала БД, потом брокер».
3. **At-least-once + идемпотентность.** Доставка может дублироваться; клиент дедуплицирует по `event_id`/`client_msg_id`. Потеря невозможна: всё, что не подтверждено, догоняется через `/sync`.
4. **Протокол — контракт, а не реализация.** Схема (Protobuf) версионируется; JSON — представление MVP; добавление полей обратносовместимо.
5. **E2EE — не режим, а слой.** Сервер оперирует конвертами; всё, что можно не знать, — не знает.
6. **Наблюдаемость с первого дня.** Каждый запрос — структурный лог с `request_id`, метрики RED, трассировка OTel (семплирование).
7. **Обратная совместимость.** Старые клиенты не ломаются: `min_supported_version`, feature flags, grace-период.

---

## 3. Контекст (C4, уровень 1)

```mermaid
flowchart LR
  U[Пользователь] -->|iOS / Android| C[NEXUS Client]
  C -->|HTTPS REST + WSS| E[Edge: Caddy]
  E --> S[NEXUS Server nexusd]
  S --> P[(PostgreSQL 17)]
  S --> O[(S3-совместимое хранилище)]
  S --> R[(Redis — опционально)]
  S --> A[APNs]
  S --> F[FCM]
  OP[Оператор поддержки] --> ADM[Admin / Support Console]
  ADM --> S
  S --> M[Metrics / Logs / Traces]
```

Внешние зависимости: APNs, FCM, S3, SMTP (email-коды/уведомления), опционально SMS-провайдер. Всё остальное — внутри.

---

## 4. Контейнеры (C4, уровень 2)

```mermaid
flowchart TB
  subgraph Client
    UI[UI: SwiftUI / Compose]
    SYNC[Sync Engine]
    CRYPTO[Crypto Core: OpenMLS FFI]
    DB[(SQLite / GRDB)]
    UI --> SYNC --> DB
    SYNC --> CRYPTO
  end

  subgraph Edge
    CADDY[Caddy: TLS, rate limit, WAF-lite]
  end

  subgraph Backend[nexusd — модульный монолит]
    API[HTTP API]
    WS[WebSocket Hub]
    AUTH[auth]
    USERS[users]
    DEV[devices]
    CHATS[chats]
    MSG[messages]
    GRP[groups]
    CHN[channels]
    MEDIA[media]
    KEYS[keys]
    NOTIF[notifications]
    SUP[support]
    MOD[moderation]
    SEARCH[search]
    ADMIN[admin]
    API --> AUTH & USERS & DEV & CHATS & MSG & GRP & CHN & MEDIA & KEYS & SUP & MOD & SEARCH & ADMIN
    WS --> NOTIF
  end

  subgraph Data
    PG[(PostgreSQL)]
    S3[(S3)]
    RD[(Redis)]
  end

  Client -->|HTTPS / WSS| CADDY --> API & WS
  Backend --> PG & S3 & RD
  NOTIF --> APNs & FCM
```

**Почему WebSocket-хаб внутри процесса:** на одном узле не нужен отдельный pub/sub. Интерфейс `Hub` абстрагирует транспорт; при переходе на несколько узлов реализация подменяется на Redis Pub/Sub или NATS — без изменения вызывающего кода.

---

## 5. Backend-модули

Каждый модуль — пакет `internal/<name>` с файлами `api.go` (публичный интерфейс), `service.go` (реализация), `store.go` (SQL), `events.go`, `*_test.go`. Модуль не импортирует `store` другого модуля напрямую — только через интерфейс.

### 5.1. auth

**Ответственность:** регистрация, вход, passkeys, OTP, 2FA, выпуск/ротация токенов, защита от перебора.

**Ключевые сущности:** `users` (частично), `auth_identities`, `auth_challenges`, `sessions`, `refresh_tokens`, `login_attempts`, `passkey_credentials`.

**Интерфейс (эскиз):**

```go
type Service interface {
    StartRegistration(ctx context.Context, req RegisterStart) (Challenge, error)
    VerifyRegistration(ctx context.Context, req RegisterVerify) (Session, error)
    StartLogin(ctx context.Context, req LoginStart) (Challenge, error)
    VerifyLogin(ctx context.Context, req LoginVerify) (Session, error)
    BeginPasskeyLogin(ctx context.Context) (PasskeyOptions, error)
    FinishPasskeyLogin(ctx context.Context, assertion []byte) (Session, error)
    Refresh(ctx context.Context, refreshToken string) (Session, error)
    RevokeSession(ctx context.Context, sessionID string, reason string) error
}
```

**Решения:**
- Основной способ — **passkey (WebAuthn)** + **email/phone OTP** как fallback. Пароль — опционально, Argon2id.
- Сессия = `session_id` (ULID) + opaque `access_token` (32 bytes, хранится в БД как SHA-256) + `refresh_token` (ротация при каждом использовании, reuse-detection).
- Привязка сессии к устройству обязательна: `device_id` в токене; вход с нового устройства требует подтверждения (код/QR).
- Rate limit: по IP, по идентификатору, по устройству; экспоненциальный backoff; блокировка после N неудач (см. `SECURITY.md`).

### 5.2. users

Профили (`display_name`, `username`, `bio`, `avatar_media_id`), приватность (`privacy_settings`: кто видит телефон/последний онлайн/аватар/био), блокировки (`blocks`), контакты (`contacts`), удаление аккаунта (soft delete + grace 30 дней).

**Username:** `^[a-z][a-z0-9_]{4,31}$`, уникальный индекс `lower(username)`, резервирование имён, смена с cooldown.

### 5.3. devices

Реестр устройств (`devices`: `device_id`, `platform`, `name`, `app_version`, `push_token`, `last_seen`, `created_at`, `revoked_at`), линковка нового устройства по QR, верификация (safety number / MLS-подпись), удаление устройства (trigger: удаление leaf из MLS-групп).

**Линковка (QR):** новое устройство показывает QR с `link_token` (TTL 2 мин, одноразовый); существующее сканирует и подтверждает; сервер выдаёт `device_id` + сессию; устройства обмениваются ключами через сервер (публичные ключи), проверка — по короткому коду.

### 5.4. chats

Диалоги и членство. Модель: `chats` (id, type: `direct|group|channel`, title, avatar, `created_by`), `chat_members` (chat_id, user_id, role, joined_at, left_at, `last_read_seq`), `dialogs` (user_id, chat_id, `last_message_id`, unread_count, pinned, muted_until, folder).

**Лента чатов** — материализованное представление `dialogs`, обновляется в той же транзакции, что и сообщение (или асинхронно с идемпотентной проекцией; см. ADR-0003).

### 5.5. messages

**Ответственность:** приём, хранение, редактирование, удаление, реакции, пины, черновики, read receipts, поиск по сообщениям (MVP — PostgreSQL FTS).

**Сущности:** `messages` (id ULID, chat_id, sender_id, sender_device_id, `client_msg_id`, `type`, `body` (JSONB: текст/entities/вложение), `reply_to`, `thread_root`, `created_at`, `edited_at`, `deleted_at`, `seq` — номер в чате), `message_revisions`, `reactions`, `pins`, `drafts`, `read_state`.

**Инварианты:**
- Уникальность `(sender_device_id, client_msg_id)` — защита от дублей.
- `seq` монотонно растёт в пределах чата; выдаётся в транзакции (`UPDATE chats SET last_seq = last_seq + 1 RETURNING last_seq` — узкое место при высокой конкурентности; альтернатива — sequence per chat, см. ADR-0004).
- Удаление — tombstone, не физическое удаление (кроме GDPR-запросов и TTL-политики).
- Редактирование создаёт ревизию; UI показывает «изменено» (прозрачность).

### 5.6. groups

Группы, роли (`owner|admin|moderator|member`), права (`permissions` bitmask: send_messages, add_members, pin, delete, ban), приглашения (ссылка/QR, TTL, лимит), журнал действий (`group_audit_log`).

**Модель прав:** битовая маска на роль, переопределения на участника (не более N). Проверка — в сервисном слое, не в SQL.

### 5.7. channels

Каналы: публикация, подписчики, комментарии (обсуждение привязано к посту), админы, категории, поиск. Модель данных переиспользует `chats` с `type=channel` + `channel_posts` (или `messages` с `is_post`).

**Решение:** не плодить вторую модель сообщений; пост — сообщение с `type=post`, комментарии — обычные сообщения в привязанном чате обсуждения (`discussion_chat_id`). Это упрощает синхронизацию.

### 5.8. media

Загрузка/скачивание файлов через S3, варианты (thumbnail, preview, waveform), проверка типа (magic bytes), лимиты, вирусы (ClamAV опционально), доступ по подписанным URL с коротким TTL, привязка к сообщению (`attachments`).

**Протокол загрузки:** `POST /v1/media/uploads` → `upload_id` + presigned multipart URLs; клиент грузит части напрямую в S3 (не через сервер); `POST /v1/media/uploads/{id}/complete` → сервер проверяет ETag/размер, создаёт `media` запись, генерирует варианты; `GET /v1/media/{id}/download` → presigned URL (TTL 5 мин).

**E2EE-вложения:** клиент шифрует файл (AES-256-GCM, ключ на файл), загружает шифротекст; ключ передаётся в E2EE-сообщении (MLS application message). Сервер не может создать превью — превью генерирует клиент и загружает отдельно (зашифрованным).

### 5.9. keys

Публикация и выдача ключевого материала: `device_keys` (identity key, signed prekey, one-time prekeys для vodozemac-режима), `mls_key_packages` (KeyPackage на устройство, одноразовые), `mls_group_state` не хранится на сервере (только у клиентов).

**API:** `PUT /v1/keys/devices/{device_id}`, `GET /v1/keys/users/{user_id}` (все активные устройства), `POST /v1/keys/keypackages` (пополнить), `GET /v1/keys/keypackages/{user_id}`.

### 5.10. notifications

Push-токены, настройки (mute, preview), отправка APNs/FCM, throttling, «тихие» уведомления для E2EE (без текста, только «новое сообщение»), badge counts.

**Правило:** push-payload никогда не содержит открытый текст при включённом `hide_content` (по умолчанию — скрыто). Для E2EE — только `chat_id`, `message_id` (opaque), `sender_display_name` (если разрешено).

### 5.11. support

Тикеты, сообщения тикета, вложения, диагностика (с согласия), статусы, приоритеты, SLA-таймеры, назначение операторов, внутренние заметки, CSAT, апелляции.

**Ключевое:** тикет — это чат особого типа (`support_thread`) с оператором; клиент видит его в отдельном разделе, не в общем списке чатов. Это переиспользует message pipeline и sync, но с другой политикой доступа.

### 5.12. moderation

Жалобы (`reports`), кейсы (`moderation_cases`), решения (`sanctions`: warn/mute/ban/restrict, срок, причина), апелляции (`appeals`), аудит (`moderation_audit_log`), статистика для Transparency Center.

**Принцип:** каждое ограничение имеет машиночитаемую причину, срок и ссылку на апелляцию; решение можно обжаловать; апелляция рассматривается человеком.

### 5.13. search

MVP: PostgreSQL `tsvector` + `pg_trgm` по сообщениям (в пределах чата, с учётом прав), пользователям (username/имя), чатам. Позже — OpenSearch/Meilisearch как отдельный сервис (триггер: >10M сообщений или p95 > 300 мс).

**E2EE-ограничение:** поиск по E2EE-сообщениям — только локальный (на устройстве). Серверный поиск — только для не-E2EE (системные, support, публичные каналы, если решим хранить их открыто).

### 5.14. admin

Бэк-офис: операторы, роли, доступ к тикетам/кейсам, аудит, фичефлаги, статистика. Отдельный бинарник/порт, отдельная аутентификация (WebAuthn + IP allowlist), не доступен из клиентского API.

---

## 6. Потоки

### 6.1. Отправка сообщения

```mermaid
sequenceDiagram
  participant C as Client
  participant A as API
  participant M as messages
  participant DB as PostgreSQL
  participant H as WS Hub
  participant R as Recipient

  C->>A: POST /v1/chats/{id}/messages (client_msg_id, ciphertext)
  A->>A: authn, rate limit, membership check
  A->>M: Send(chat, sender, device, client_msg_id, payload)
  M->>DB: BEGIN; insert message; bump chat.seq; insert outbox events (per member device); update dialogs; COMMIT
  M-->>A: message + seq
  A-->>C: 201 {message_id, seq, server_time}
  M->>H: publish(event)
  H->>R: WS event (seq, envelope)
  R-->>H: ack(seq)
```

**Гарантии:** если ответ потерян, клиент повторяет с тем же `client_msg_id` → сервер возвращает существующее сообщение (200, не 201). Если получатель offline — событие лежит в `device_outbox` и будет отдано при `/sync`.

### 6.2. Синхронизация после офлайна

1. Клиент открывает WS, отправляет `hello {device_id, last_seq}`.
2. Сервер: если `last_seq` >= `head_seq` — online; иначе отдаёт `sync_batch` (до 500 событий) и `has_more`.
3. Клиент применяет события в порядке `seq`, дедуплицирует по `event_id`, подтверждает `ack(seq)`.
4. Сервер удаляет подтверждённые события из `device_outbox` (retention: 30 дней, потом — только снапшот диалогов).

**Компакция:** если устройство отсутствовало > 30 дней, вместо событий отдаётся снапшот (`GET /v1/sync/snapshot`), затем инкремент.

### 6.3. Загрузка медиа

См. 5.8. Ключевой момент: файл не проходит через Go-сервер (кроме small-file пути), что снимает нагрузку и позволяет масштабировать хранилище независимо.

### 6.4. Линковка устройства

```mermaid
sequenceDiagram
  participant N as New device
  participant S as Existing device
  participant API as Server
  N->>API: POST /v1/devices/link/start
  API-->>N: link_token + QR
  S->>S: scan QR
  S->>API: POST /v1/devices/link/confirm {link_token, device_pubkey}
  API->>API: create device, issue session, enqueue key exchange
  API-->>N: session (poll or WS)
  N->>API: publish MLS KeyPackage
  S->>N: (via MLS) добавить leaf в группы
```

### 6.5. Тикет поддержки

1. Клиент: `POST /v1/support/tickets` (category, description, attachments, diagnostics consent).
2. Сервер: создаёт тикет, запускает диагностический сценарий (если применимо), ставит в очередь с приоритетом.
3. Оператор видит тикет в консоли, отвечает; ответ приходит как сообщение в `support_thread`.
4. Закрытие → CSAT; при несогласии — reopen в течение 14 дней.

---

## 7. Клиентская архитектура

### 7.1. Общая модель (обе платформы)

Слои:

1. **UI** (SwiftUI / Jetpack Compose) — без бизнес-логики.
2. **Feature/ViewModel** — состояние экранов, вызовы use cases.
3. **Domain/UseCases** — отправка, синхронизация, открытие чата.
4. **Data** — репозитории: `MessageRepository`, `ChatRepository`, `MediaRepository`, `KeyRepository`.
5. **Local store** — SQLite (GRDB на iOS, Room на Android) — источник истины для UI.
6. **Network** — HTTP-клиент + WS-клиент с backoff и очередью.
7. **Crypto** — OpenMLS через FFI (UniFFI/C-ABI) + Keychain/Keystore.

**Правило:** UI читает только из локальной БД (Flow/Combine), сеть пишет в БД, UI реагирует. Это даёт офлайн-первый UX и одинаковое поведение платформ.

### 7.2. iOS

- Swift 6, SwiftUI, Observation.
- GRDB (SQLite) с миграциями; WAL.
- Keychain: `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` для ключей сессий; Secure Enclave — для ключа, разблокирующего мастер-ключ (P-256), где доступно.
- URLSession + `URLSessionWebSocketTask`; background: BGAppRefreshTask (не гарантирован), push → fetch.
- APNs: Notification Service Extension для расшифровки/скрытия контента (если разрешено), Notification Content Extension — нет.
- Dynamic Island / Live Activities — только для звонков (позже), не в MVP.

### 7.3. Android

- Kotlin 2.x, Compose, Coroutines/Flow.
- Room + SQLCipher (или SQLDelight) для шифрования локальной БД; ключ в Android Keystore (StrongBox, если есть).
- WorkManager для retry/загрузок; FCM (HTTP v1).
- Foreground service для активного WS-соединения (с уведомлением) — только когда нужно; иначе — push + периодический sync.
- Минимальная версия: API 26 (Android 8) — компромисс охвата и Keystore.

### 7.4. Синхронизация на клиенте

- Единый `SyncEngine`: держит `last_seq` на устройство, применяет события транзакционно (БД + проекции), обновляет UI.
- Оптимистичная отправка: сообщение сразу в локальной БД со статусом `sending`, при ответе — `sent` + серверный id; при ошибке — `failed` с retry.
- Дедупликация по `client_msg_id` и `event_id`.
- Конфликты: сервер — источник истины по порядку; локальные правки (черновики, реакции) мержатся по правилам «last-write-wins с серверным timestamp».

---

## 8. Технологический стек и обоснование

### 8.1. Backend: Go

| Критерий | Go | Rust | C# | TypeScript |
|---|---|---|---|---|
| Скорость разработки | высокая | низкая | средняя | высокая |
| Производительность | высокая | очень высокая | высокая | средняя |
| Экосистема IM | teamgram, gramsrv, tinode | privchat (мал) | mytelegram, ferrite | Rocket.Chat |
| Найм | широкий | узкий | средний | широкий |
| Ops (1 бинарник) | да | да | средне | нет (Node) |
| FFI с Rust-крипто | cgo | — | P/Invoke | N-API |

**Решение:** Go. Ключевой аргумент — стоимость владения и найма при достаточной производительности; cgo-биндинг к OpenMLS допустим (крипто-вызовы редки по сравнению с I/O).

### 8.2. БД: PostgreSQL

| Критерий | PostgreSQL | MongoDB | Cassandra |
|---|---|---|---|
| Транзакции | ACID | документные, слабее | eventual |
| Сложные выборки (чаты, права) | да | средне | нет |
| Ops на 1 VPS | да | да | тяжело |
| Экосистема Go | pgx/sqlc | mongo-driver | gocql |

**Решение:** PostgreSQL. JSONB — для гибких payload'ов (entities, attachments), FTS — для поиска, `LISTEN/NOTIFY` — опционально для локального pub/sub.

### 8.3. Транспорт: HTTPS + WSS (не gRPC для клиентов)

- gRPC хорош для внутренних вызовов, но мобильные сети/прокси/отладка/кэширование хуже.
- REST даёт простую диагностику, версионирование, кэш, ретраи.
- WS — единственный канал событий; fallback — long-polling `GET /v1/events?since=` для сетей, где WS блокируется.

### 8.4. Хранилище: S3-совместимое

MinIO (dev/self-hosted) → Cloudflare R2 или Backblaze B2 (prod). Абстракция `BlobStore` с интерфейсом; смена провайдера — конфиг, не код.

### 8.5. Клиенты: native

SwiftUI и Compose. Не KMP/Flutter для UI в MVP: нативные анимации, доступность, push, Keystore/Keychain, размер приложения. Общий код — только протокол/крипто через Rust-библиотеку.

---

## 9. Границы масштабирования

| Триггер | Что выносим | Как |
|---|---|---|
| > 5k одновременных WS на узел | WS-хаб → отдельный сервис + Redis/NATS pub/sub | интерфейс `Hub` уже абстрагирует |
| p95 записи сообщений > 100 мс | шардирование `messages` по `chat_id` | партиционирование PostgreSQL по hash |
| > 50k MAU / рост БД | read-replica для лент/поиска | pgx + отдельный пул |
| Медиа > 1 TB | S3 + CDN | уже S3, добавить CDN |
| Поиск > 10M сообщений | OpenSearch | отдельный сервис, асинхронная индексация |
| Звонки | SFU (LiveKit/pion) + TURN | отдельный сервис, не в MVP |

**Не делаем до триггера:** Kubernetes, Kafka, микросервисы, Cassandra, отдельный Redis-кластер, service mesh.

---

## 10. Структура репозитория

```
nexusgram/
├── cmd/
│   ├── nexusd/            # основной сервер
│   ├── nexusctl/          # CLI: миграции, операторы, бэкапы
│   └── nexus-admin/       # бэк-офис (отдельный порт)
├── internal/
│   ├── auth/
│   ├── users/
│   ├── devices/
│   ├── chats/
│   ├── messages/
│   ├── groups/
│   ├── channels/
│   ├── media/
│   ├── keys/
│   ├── notifications/
│   ├── support/
│   ├── moderation/
│   ├── search/
│   ├── admin/
│   ├── platform/          # config, logging, metrics, tracing, db, blobstore, ids
│   └── transport/         # http, ws, middleware
├── pkg/
│   ├── protocol/          # сгенерированные типы, версии
│   └── crypto/            # обёртки над OpenMLS (cgo/ffi)
├── migrations/
├── deploy/
│   ├── docker/
│   ├── systemd/
│   └── caddy/
├── api/                   # OpenAPI + Protobuf-схемы
├── clients/
│   ├── ios/
│   └── android/
├── docs/
│   └── adr/
└── tests/
    ├── integration/
    └── load/
```

---

## 11. Architecture Decision Records

| ADR | Решение | Статус |
|---|---|---|
| ADR-0001 | Go как язык бэкенда | accepted |
| ADR-0002 | Собственный протокол REST+WSS, не MTProto/gRPC | accepted |
| ADR-0003 | Транзакционный outbox + per-device seq | accepted |
| ADR-0004 | Генерация `seq` в чате: `UPDATE ... RETURNING` vs sequence | **pending** (нужен бенчмарк) |
| ADR-0005 | MLS (OpenMLS) для 1:1 и групп | **proposed** (прототип) |
| ADR-0006 | PostgreSQL как единственная БД на старте | accepted |
| ADR-0007 | S3-совместимое хранилище, presigned multipart | accepted |
| ADR-0008 | Поддержка — собственный модуль, не Chatwoot | accepted |
| ADR-0009 | Push по умолчанию без содержимого | accepted |

---

## 12. Что сознательно НЕ входит в MVP

- Голосовые/видеозвонки (только архитектурные заделы: TURN/SFU-интерфейсы, но не реализация).
- Боты, Mini Apps, платежи, стикеры, истории, каналы с миллионами подписчиков.
- Федерация (Matrix-подобная) — несовместима с моделью MVP.
- Полнотекстовый поиск по E2EE на сервере (только локальный).
- Веб/десктоп-клиенты (после мобильных).
- Мультирегиональность и шардирование.

---

## 13. Проверка архитектуры (чек-лист перед Stage 2)

- [ ] Прототип: send → outbox → WS → ack → sync после реконнекта (Go + PostgreSQL).
- [ ] Прототип: OpenMLS 1:1 на двух устройствах (Rust + FFI), включая добавление второго устройства.
- [ ] Бенчмарк `seq`-генерации (ADR-0004).
- [ ] Нагрузочный тест: 1k WS, 100 msg/s, p95 < 300 мс.
- [ ] Restore из бэкапа на чистом VPS (RTO ≤ 1 ч).
- [ ] Юридическая проверка лицензий (`LICENSES.md`).
