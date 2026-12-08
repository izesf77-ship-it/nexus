# NEXUS — Database Design

**СУБД:** PostgreSQL 17
**Драйвер:** `pgx/v5`
**Генерация:** `sqlc` (типизированные запросы, без ORM)
**Миграции:** `goose`, файлы `migrations/NNNN_name.up.sql` / `.down.sql`
**Дата:** 2026-11-30

---

## 1. Принципы

1. **Одна БД на старте.** Никаких MongoDB/Cassandra. JSONB — для гибких payload, но не для того, что нужно индексировать.
2. **ULID как PK** (`text`/`uuid`): монотонность, отсутствие sequence-hotspot, удобная сортировка. В БД — `text` (26) для читаемости, с `CHECK` на формат.
3. **`timestamptz` везде**, хранение в UTC, отображение — на клиенте.
4. **Мягкое удаление** для пользовательских сущностей (`deleted_at`), физическое — только по GDPR-запросу/TTL.
5. **Транзакционный outbox** — события пишутся в той же транзакции, что и доменные изменения.
6. **Никаких триггеров для бизнес-логики.** Триггеры — только для `updated_at` (и то опционально).
7. **Индексы — под запросы.** Каждый индекс обоснован запросом в этом документе.

---

## 2. ERD (ядро)

```mermaid
erDiagram
  users ||--o{ devices : "has"
  users ||--o{ auth_identities : "has"
  users ||--o{ sessions : "has"
  users ||--o{ chats : "member via chat_members"
  chats ||--o{ chat_members : "has"
  chats ||--o{ messages : "contains"
  messages ||--o{ message_revisions : "history"
  messages ||--o{ attachments : "has"
  media ||--o{ attachments : "referenced"
  devices ||--o{ device_outbox : "events"
  users ||--o{ read_state : "reads"
  users ||--o{ reports : "files"
  moderation_cases ||--o{ appeals : "appealed"
  users ||--o{ tickets : "opens"
  tickets ||--o{ ticket_messages : "contains"
```

---

## 3. Пользователи и доступ

### 3.1. `users`

```sql
CREATE TABLE users (
    id              text PRIMARY KEY CHECK (id ~ '^[0-9A-HJKMNP-TV-Z]{26}$'),
    username        text UNIQUE,                    -- lower(username), NULL допустим
    display_name    text NOT NULL CHECK (char_length(display_name) BETWEEN 1 AND 64),
    bio             text CHECK (char_length(bio) <= 512),
    avatar_media_id text REFERENCES feed_media(id) ON DELETE SET NULL,  -- FK добавлен в 0016
    username_changed_at timestamptz,                -- добавлено в 0016: когда менялся @handle
    phone_hash      bytea,                          -- HMAC(phone, server_pepper), для поиска
    email_hash      bytea,
    status          text NOT NULL DEFAULT 'active' CHECK (status IN ('active','suspended','deleted')),
    created_at      timestamptz NOT NULL DEFAULT now(),
    updated_at      timestamptz NOT NULL DEFAULT now(),
    deleted_at      timestamptz
);
CREATE UNIQUE INDEX users_username_lower_idx ON users (lower(username)) WHERE username IS NOT NULL;
CREATE INDEX users_phone_hash_idx ON users (phone_hash) WHERE phone_hash IS NOT NULL;
```

**Почему `phone_hash`, а не телефон:** сервер не хранит номер в открытом виде; поиск по контактам — по HMAC с серверным pepper (pepper в секретах, ротация — двойной хеш). Это снижает ущерб от утечки БД.

### 3.2. `auth_identities`

```sql
CREATE TABLE auth_identities (
    id            text PRIMARY KEY,
    user_id       text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    kind          text NOT NULL CHECK (kind IN ('passkey','email','phone','password')),
    identifier    text NOT NULL,          -- email/phone (нормализованный) или credential_id passkey
    secret_hash   bytea,                  -- Argon2id для password; NULL для passkey
    verified_at   timestamptz,
    created_at    timestamptz NOT NULL DEFAULT now(),
    UNIQUE (kind, identifier)
);
CREATE INDEX auth_identities_user_idx ON auth_identities (user_id);
```

### 3.3. `devices`

```sql
CREATE TABLE devices (
    id             text PRIMARY KEY,
    user_id        text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    platform       text NOT NULL CHECK (platform IN ('ios','android','web','desktop')),
    name           text NOT NULL,
    app_version    text,
    push_token     text,
    push_provider  text CHECK (push_provider IN ('apns','fcm')),
    last_seq       bigint NOT NULL DEFAULT 0,   -- счётчик исходящих событий устройства (POC A)
    last_acked_seq bigint NOT NULL DEFAULT 0,
    last_seen_at   timestamptz,
    created_at     timestamptz NOT NULL DEFAULT now(),
    revoked_at     timestamptz
);
CREATE INDEX devices_user_idx ON devices (user_id) WHERE revoked_at IS NULL;
```

### 3.4. `sessions` / `refresh_tokens`

```sql
CREATE TABLE sessions (
    id            text PRIMARY KEY,
    user_id       text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    device_id     text NOT NULL REFERENCES devices(id) ON DELETE CASCADE,
    created_at    timestamptz NOT NULL DEFAULT now(),
    last_used_at  timestamptz,
    revoked_at    timestamptz,
    revoked_reason text
);

CREATE TABLE refresh_tokens (
    id          text PRIMARY KEY,
    session_id  text NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
    token_hash  bytea NOT NULL UNIQUE,      -- SHA-256(token)
    expires_at  timestamptz NOT NULL,
    used_at     timestamptz,
    replaced_by text,
    created_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX refresh_tokens_session_idx ON refresh_tokens (session_id);
```

**Reuse detection:** если пришёл `used_at IS NOT NULL` токен — отозвать всю сессию и записать security-событие.

### 3.5. `login_attempts`

```sql
CREATE TABLE login_attempts (
    id          bigserial PRIMARY KEY,
    identifier  text NOT NULL,      -- email/phone/username (хешировать при записи)
    ip          inet,
    device_id   text,
    success     boolean NOT NULL,
    reason      text,
    created_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX login_attempts_identifier_time_idx ON login_attempts (identifier, created_at DESC);
```

Партиционирование по месяцу — позже (retention 90 дней).

---

## 4. Чаты и сообщения

### 4.1. `chats`

```sql
CREATE TABLE chats (
    id                 text PRIMARY KEY,
    type               text NOT NULL CHECK (type IN ('direct','group','channel','support')),
    title              text,
    avatar_media_id    text,                       -- FK на media добавляется после её создания
    created_by         text REFERENCES users(id),
    last_seq           bigint NOT NULL DEFAULT 0,
    discussion_chat_id text REFERENCES chats(id),   -- для каналов
    encryption         text NOT NULL DEFAULT 'mls' CHECK (encryption IN ('mls','none')),
    created_at         timestamptz NOT NULL DEFAULT now(),
    updated_at         timestamptz NOT NULL DEFAULT now(),
    deleted_at         timestamptz
);
```

### 4.2. `chat_members`

```sql
CREATE TABLE chat_members (
    chat_id     text NOT NULL REFERENCES chats(id) ON DELETE CASCADE,
    user_id     text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    role        text NOT NULL DEFAULT 'member'
                CHECK (role IN ('owner','admin','moderator','member')),
    permissions bigint NOT NULL DEFAULT 0,       -- bitmask, см. ниже
    joined_at   timestamptz NOT NULL DEFAULT now(),
    left_at     timestamptz,
    invited_by  text REFERENCES users(id),
    pinned_at   timestamptz,                     -- 0016: личное закрепление чата
    muted_until timestamptz,                     -- 0016: личный мьют до момента
    PRIMARY KEY (chat_id, user_id)
);
CREATE INDEX chat_members_user_idx ON chat_members (user_id) WHERE left_at IS NULL;
```

`pinned_at` и `muted_until` живут на членстве, а не на чате, потому что это **взгляд участника** на свой список. Собеседник не должен узнать, что его замьютили, и не должен увидеть чужое закрепление. Отсюда же следует, что эти поля нельзя выносить в `chats`: при группе на 500 человек это была бы одна строка на всех с гонками.

**Битовая маска прав** (совместима с JSON-конфигом):

| Бит | Право |
|---|---|
| 1 | `send_messages` |
| 2 | `send_media` |
| 4 | `add_members` |
| 8 | `remove_members` |
| 16 | `pin_messages` |
| 32 | `delete_messages` |
| 64 | `ban_members` |
| 128 | `manage_chat` |
| 256 | `post_to_channel` |

### 4.3. `messages`

```sql
CREATE TABLE messages (
    id               text PRIMARY KEY,
    chat_id          text NOT NULL REFERENCES chats(id) ON DELETE CASCADE,
    chat_seq         bigint NOT NULL,
    sender_id        text NOT NULL REFERENCES users(id),
    sender_device_id text NOT NULL REFERENCES devices(id),
    client_msg_id    uuid NOT NULL,
    type             text NOT NULL DEFAULT 'text',   -- text|media|system|mls_control|reaction
    payload          jsonb NOT NULL DEFAULT '{}'::jsonb,
    reply_to         text REFERENCES messages(id),
    thread_root      text REFERENCES messages(id),
    edit_count       int NOT NULL DEFAULT 0,
    created_at       timestamptz NOT NULL DEFAULT now(),
    edited_at        timestamptz,
    deleted_at       timestamptz,
    UNIQUE (chat_id, chat_seq),
    UNIQUE (sender_device_id, client_msg_id)
);
CREATE INDEX messages_chat_time_idx ON messages (chat_id, created_at DESC) WHERE deleted_at IS NULL;
CREATE INDEX messages_chat_seq_idx ON messages (chat_id, chat_seq DESC);
CREATE INDEX messages_sender_idx ON messages (sender_id, created_at DESC);
```

**`payload`** (JSONB) для не-E2EE/системных сообщений:

```json
{"text":"...","entities":[{"type":"bold","offset":0,"length":4}]}
```

**E2EE:** `payload` содержит `{"encryption":{"scheme":"mls","epoch":7,"ciphertext":"base64"}}`; сервер не интерпретирует.

**Партиционирование:** по `chat_id` (hash) при > 50M строк. До этого — не нужно.

### 4.4. `message_revisions`

```sql
CREATE TABLE message_revisions (
    message_id  text NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
    revision    int NOT NULL,
    payload     jsonb NOT NULL,
    editor_id   text NOT NULL REFERENCES users(id),
    created_at  timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (message_id, revision)
);
```

Прозрачность: UI показывает «изменено» + историю (по политике чата/приватности).

### 4.5. `read_state`

```sql
CREATE TABLE read_state (
    user_id          text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    chat_id          text NOT NULL REFERENCES chats(id) ON DELETE CASCADE,
    last_read_seq    bigint NOT NULL DEFAULT 0,
    last_read_msg_id text,
    unread_count     int NOT NULL DEFAULT 0,
    mention_count    int NOT NULL DEFAULT 0,
    updated_at       timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (user_id, chat_id)
);
```

### 4.5.1. `delivery_state`

```sql
CREATE TABLE delivery_state (
    chat_id       text NOT NULL REFERENCES chats(id) ON DELETE CASCADE,
    user_id       text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    delivered_seq bigint NOT NULL DEFAULT 0,
    updated_at    timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (chat_id, user_id)
);
```

Высшая точка `chat_seq`, подтверждённая хотя бы одним устройством
пользователя. Хранится отдельно от `device_outbox`, чтобы список чатов не
сканировал весь outbox переписки ради двух галочек. Обновляется в той же
транзакции, что и ACK устройства; прочтение тоже поднимает маркер, потому
что прочитать недоставленное сообщение нельзя.

### 4.6. `message_reactions`

```sql
CREATE TABLE message_reactions (
    message_id text NOT NULL REFERENCES messages (id) ON DELETE CASCADE,
    user_id    text NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    emoji      text NOT NULL CHECK (char_length(emoji) BETWEEN 1 AND 16),
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (message_id, user_id)
);
CREATE INDEX message_reactions_message_idx ON message_reactions (message_id);
```

Первичный ключ `(message_id, user_id)` — это и есть правило «одна реакция на человека на сообщение». Перенос с ❤️ на 👍 — это `UPDATE` той же строки, а не вторая запись, поэтому чипы не могут разъехаться с реальностью. Проектная таблица `reactions` из §4.6 старой редакции (PK по трём колонкам, до 32 символов) не создавалась: она допускала несколько эмодзи от одного человека, а UI Telegram так не работает.

Счётчик и признак «моя» не хранятся: они считаются `GROUP BY emoji` при чтении, иначе пришлось бы держать денормализацию в согласии с каждой вставкой.

### 4.7. `pins`, `drafts`

```sql
CREATE TABLE pins (
    chat_id    text NOT NULL REFERENCES chats(id) ON DELETE CASCADE,
    message_id text NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
    pinned_by  text NOT NULL REFERENCES users(id),
    pinned_at  timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (chat_id, message_id)
);

CREATE TABLE drafts (
    user_id    text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    chat_id    text NOT NULL REFERENCES chats(id) ON DELETE CASCADE,
    payload    jsonb NOT NULL,
    updated_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (user_id, chat_id)
);
```

### 4.8. `dialogs` (проекция ленты)

```sql
CREATE TABLE dialogs (
    user_id         text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    chat_id         text NOT NULL REFERENCES chats(id) ON DELETE CASCADE,
    last_message_id text,
    last_message_at timestamptz,
    unread_count    int NOT NULL DEFAULT 0,
    pinned          boolean NOT NULL DEFAULT false,
    muted_until     timestamptz,
    folder          text,
    PRIMARY KEY (user_id, chat_id)
);
CREATE INDEX dialogs_user_sort_idx ON dialogs (user_id, pinned DESC, last_message_at DESC);
```

**Обновление:** в транзакции отправки сообщения (для MVP). При росте — асинхронная проекция из outbox (ADR-0003).

### 4.9. `system_chats`, `system_events`

```sql
-- Официальный аккаунт: одна строка в users, помеченная is_system.
ALTER TABLE users ADD COLUMN is_system boolean NOT NULL DEFAULT false;
ALTER TABLE users ADD COLUMN verified  boolean NOT NULL DEFAULT false;
CREATE UNIQUE INDEX users_single_system_idx ON users (is_system) WHERE is_system;

-- 0017: галочка больше не только у системного аккаунта. Вместо constraint
-- «только is_system» — журнал: verified нельзя включить без активной строки
-- в verification_grants. Выдача и отзыв — cmd/nexus-verify.
ALTER TABLE users ADD COLUMN verified_at timestamptz;
CREATE TABLE verification_grants (
    id         bigserial PRIMARY KEY,
    user_id    text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    granted_by text NOT NULL,
    note       text,
    granted_at timestamptz NOT NULL DEFAULT now(),
    revoked_at timestamptz,
    revoked_by text
);
CREATE UNIQUE INDEX verification_grants_active_idx
    ON verification_grants (user_id) WHERE revoked_at IS NULL;

-- Один канал на человека, неудаляемый (триггеры в 0011).
CREATE TABLE system_chats (
    chat_id    text PRIMARY KEY REFERENCES chats(id) ON DELETE CASCADE,
    user_id    text NOT NULL UNIQUE REFERENCES users(id) ON DELETE CASCADE,
    created_at timestamptz NOT NULL DEFAULT now()
);

-- Очередь серверных уведомлений: намерение доставить, а не доставка.
CREATE TABLE system_events (
    id           text PRIMARY KEY CHECK (id ~ '^[0-9A-HJKMNP-TV-Z]{26}$'),
    user_id      text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    kind         text NOT NULL,
    title        text NOT NULL,
    body         text NOT NULL,
    payload      jsonb NOT NULL DEFAULT '{}'::jsonb,
    dedupe_key   text NOT NULL,
    created_at   timestamptz NOT NULL DEFAULT now(),
    delivered_at timestamptz,
    message_id   text,
    UNIQUE (user_id, dedupe_key)
);
CREATE INDEX system_events_pending_idx ON system_events (created_at) WHERE delivered_at IS NULL;
CREATE INDEX system_events_user_idx ON system_events (user_id, created_at DESC);
```

**Инварианты:**
- `chats.encryption = 'none'` для типа `system`: текст пишет сервер, MLS над ним был бы ложью. Переписки людей остаются `'mls'`.
- `system_chats.user_id` уникален — второго канала у человека быть не может.
- `UNIQUE (user_id, dedupe_key)` превращает повторный вход, повторный вебхук и повторное подтверждение рассылки в no-op.
- `delivered_at IS NULL` — единственный признак, по которому воркер понимает, что доставка не состоялась. Запись события и его доставка (messages + outbox) идут одной транзакцией.

---

## 5. Медиа

```sql
CREATE TABLE media (
    id            text PRIMARY KEY,
    owner_id      text NOT NULL REFERENCES users(id),
    kind          text NOT NULL CHECK (kind IN ('image','video','audio','voice','document','sticker')),
    mime          text NOT NULL,
    size_bytes    bigint NOT NULL CHECK (size_bytes > 0),
    sha256        bytea NOT NULL,
    storage_key   text NOT NULL,               -- ключ в S3
    width         int, height int, duration_ms int,
    variants      jsonb NOT NULL DEFAULT '{}'::jsonb,  -- thumb/preview/waveform
    encrypted     boolean NOT NULL DEFAULT true,       -- E2EE-вложение
    scan_status   text NOT NULL DEFAULT 'pending' CHECK (scan_status IN ('pending','clean','infected','failed')),
    created_at    timestamptz NOT NULL DEFAULT now(),
    expires_at    timestamptz
);
CREATE INDEX media_owner_idx ON media (owner_id, created_at DESC);
CREATE UNIQUE INDEX media_sha256_idx ON media (sha256);  -- дедупликация
```

```sql
CREATE TABLE attachments (
    message_id text NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
    media_id   text NOT NULL REFERENCES media(id),
    position   int NOT NULL DEFAULT 0,
    meta       jsonb NOT NULL DEFAULT '{}'::jsonb,   -- key/nonce для E2EE
    PRIMARY KEY (message_id, media_id)
);
```

**Дедупликация:** одинаковый `sha256` → один объект в S3; ссылки из разных сообщений. Удаление — по ref-count (или TTL + GC).

---

## 6. События и синхронизация

### 6.1. `device_outbox`

```sql
CREATE TABLE device_outbox (
    device_id  text NOT NULL REFERENCES devices(id) ON DELETE CASCADE,
    seq        bigint NOT NULL,
    event_id   text NOT NULL,
    type       text NOT NULL,
    chat_id    text,
    -- добавлено в 0015: общий для всех устройств номер сообщения в чате,
    -- по нему считаются подтверждения доставки и прочтения.
    chat_seq   bigint,
    payload    jsonb NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    -- добавлено в POC A (миграция 0002): учёт доставки и retry
    delivered_at    timestamptz,
    acked_at        timestamptz,
    attempts        integer NOT NULL DEFAULT 0,
    next_attempt_at timestamptz NOT NULL DEFAULT now(),
    claimed_at      timestamptz,
    claimed_by      text,
    PRIMARY KEY (device_id, seq)
);
CREATE INDEX device_outbox_created_idx ON device_outbox (created_at);

-- POC A (миграция 0004): dispatcher ищет только претендуемые строки.
CREATE INDEX device_outbox_claimable_idx
    ON device_outbox (device_id, seq)
    WHERE delivered_at IS NULL AND acked_at IS NULL;
```

**Запись:** в транзакции изменения; `seq = devices.last_seq + 1` (или `nextval` на устройство).  
**Чтение:** `WHERE device_id=$1 AND seq > $2 ORDER BY seq LIMIT $3`.  
**Очистка:** после `ack` + retention 30 дней, партиями, `DELETE ... WHERE seq <= $1`.

**Размер:** при 50k MAU и 100 сообщениях/пользователя/день — миллионы строк; нужен партиционный GC и мониторинг bloat.

### 6.2. `chat_seq` generation

MVP:

```sql
UPDATE chats SET last_seq = last_seq + 1, updated_at = now()
WHERE id = $1 RETURNING last_seq;
```

Горячая строка на активный чат. Альтернативы — ADR-0004. Порог: > 50 msg/s в один чат → менять.

---

## 7. Поддержка и модерация

### 7.1. `tickets`

```sql
CREATE TABLE tickets (
    id             text PRIMARY KEY,
    user_id        text NOT NULL REFERENCES users(id),
    category       text NOT NULL,     -- notifications|login|media|abuse|billing|other
    subject        text NOT NULL,
    status         text NOT NULL DEFAULT 'open'
                   CHECK (status IN ('open','pending_user','pending_agent','resolved','closed')),
    priority       text NOT NULL DEFAULT 'normal'
                   CHECK (priority IN ('low','normal','high','critical')),
    assigned_to    text REFERENCES admin_users(id),
    sla_first_response_at timestamptz,
    first_response_at     timestamptz,
    resolved_at    timestamptz,
    csat           int CHECK (csat BETWEEN 1 AND 5),
    diagnostics    jsonb NOT NULL DEFAULT '{}'::jsonb,   -- только с согласия
    created_at     timestamptz NOT NULL DEFAULT now(),
    updated_at     timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX tickets_queue_idx ON tickets (status, priority DESC, created_at) WHERE status IN ('open','pending_agent');
```

```sql
CREATE TABLE ticket_messages (
    id         text PRIMARY KEY,
    ticket_id  text NOT NULL REFERENCES tickets(id) ON DELETE CASCADE,
    author_id  text NOT NULL,           -- user или admin_user
    author_kind text NOT NULL CHECK (author_kind IN ('user','agent','system')),
    body       text NOT NULL,
    internal   boolean NOT NULL DEFAULT false,   -- внутренняя заметка
    created_at timestamptz NOT NULL DEFAULT now()
);
```

### 7.2. `reports` / `moderation_cases` / `appeals`

```sql
CREATE TABLE reports (
    id          text PRIMARY KEY,
    reporter_id text NOT NULL REFERENCES users(id),
    target_kind text NOT NULL CHECK (target_kind IN ('message','user','chat','channel')),
    target_id   text NOT NULL,
    reason      text NOT NULL,
    details     text,
    evidence    jsonb NOT NULL DEFAULT '{}'::jsonb,  -- media_ids, consent
    status      text NOT NULL DEFAULT 'new' CHECK (status IN ('new','triaged','actioned','rejected')),
    created_at  timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE moderation_cases (
    id           text PRIMARY KEY,
    subject_user text REFERENCES users(id),
    subject_chat text REFERENCES chats(id),
    case_type    text NOT NULL,
    severity     text NOT NULL,
    status       text NOT NULL DEFAULT 'open',
    decision     text,                 -- warn|mute|ban|restrict|none
    reason_code  text,
    public_reason text,
    starts_at    timestamptz,
    ends_at      timestamptz,
    decided_by   text REFERENCES admin_users(id),
    created_at   timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE appeals (
    id          text PRIMARY KEY,
    case_id     text NOT NULL REFERENCES moderation_cases(id),
    user_id     text NOT NULL REFERENCES users(id),
    statement   text NOT NULL,
    status      text NOT NULL DEFAULT 'submitted'
                CHECK (status IN ('submitted','in_review','upheld','overturned','rejected')),
    decided_by  text REFERENCES admin_users(id),
    decision_note text,
    created_at  timestamptz NOT NULL DEFAULT now(),
    decided_at  timestamptz
);
```

**Инвариант:** `appeals.case_id` уникален на пользователя и волну (нельзя спамить); повторная апелляция — только при новых обстоятельствах (флаг).

### 7.3. `broadcasts`, `broadcast_recipients`

```sql
CREATE TABLE broadcasts (
    id              text PRIMARY KEY,
    title           text NOT NULL CHECK (char_length(title) BETWEEN 1 AND 120),
    body            text NOT NULL CHECK (char_length(body) BETWEEN 1 AND 4000),
    link_url        text,
    audience        text NOT NULL DEFAULT 'all' CHECK (audience IN ('all','active','new')),
    status          text NOT NULL DEFAULT 'draft'
                    CHECK (status IN ('draft','queued','sending','sent','cancelled')),
    created_by      text NOT NULL DEFAULT 'admin',
    created_at      timestamptz NOT NULL DEFAULT now(),
    queued_at       timestamptz,
    sent_at         timestamptz,
    recipient_count integer NOT NULL DEFAULT 0
);

CREATE TABLE broadcast_recipients (
    broadcast_id text NOT NULL REFERENCES broadcasts(id) ON DELETE CASCADE,
    user_id      text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    enqueued_at  timestamptz,
    PRIMARY KEY (broadcast_id, user_id)
);
```

**Зачем отдельная таблица получателей.** Подтверждение фиксирует аудиторию на момент нажатия: зарегистрировавшийся позже в уже подтверждённую рассылку не попадает, а `enqueued_at IS NULL` позволяет доставить очередь после падения, не отправляя никому дважды. `dedupe_key = 'broadcast:<id>'` страхует второй раз.

---

## 8. Служебные таблицы

```sql
CREATE TABLE admin_users (
    id            text PRIMARY KEY,
    email         text UNIQUE NOT NULL,
    display_name  text NOT NULL,
    password_hash bytea,                 -- Argon2id
    totp_secret   bytea,
    role          text NOT NULL CHECK (role IN ('support','moderator','admin','owner')),
    created_at    timestamptz NOT NULL DEFAULT now(),
    disabled_at   timestamptz
);

CREATE TABLE audit_log (
    id         bigserial PRIMARY KEY,
    actor_kind text NOT NULL CHECK (actor_kind IN ('user','admin','system')),
    actor_id   text NOT NULL,
    action     text NOT NULL,
    target     text,
    metadata   jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX audit_log_actor_idx ON audit_log (actor_id, created_at DESC);

CREATE TABLE feature_flags (
    key        text PRIMARY KEY,
    enabled    boolean NOT NULL DEFAULT false,
    rollout    int NOT NULL DEFAULT 0 CHECK (rollout BETWEEN 0 AND 100),
    updated_at timestamptz NOT NULL DEFAULT now()
);
```

---

## 9. Запросы, которые определяют индексы

| Запрос | Индекс |
|---|---|
| Лента чатов пользователя | `dialogs (user_id, pinned DESC, last_message_at DESC)` |
| История чата | `messages (chat_id, chat_seq DESC)` |
| Синхронизация устройства | `device_outbox (device_id, seq)` PK |
| Поиск по username | `users_username_lower_idx` |
| Поиск по телефону | `users_phone_hash_idx` |
| Очередь тикетов | `tickets (status, priority DESC, created_at)` |
| Аудит | `audit_log (actor_id, created_at DESC)` |
| Дедуп медиа | `media_sha256_idx` |

**Поиск по сообщениям (MVP):**

```sql
ALTER TABLE messages ADD COLUMN search_tsv tsvector
  GENERATED ALWAYS AS (to_tsvector('simple', coalesce(payload->>'text',''))) STORED;
CREATE INDEX messages_search_idx ON messages USING GIN (search_tsv);
```

Для E2EE-сообщений `payload->>'text'` пуст — серверный поиск по ним невозможен (by design).

---

## 10. Retention и GDPR

| Данные | Хранение | Удаление |
|---|---|---|
| Сообщения | бессрочно (по умолчанию) | tombstone; TTL по настройке чата |
| `device_outbox` | 30 дней после ack | GC-джоба |
| Логи IP | 7 дней | автоматически |
| `login_attempts` | 90 дней | партиции |
| Медиа | пока есть ссылки + 30 дней | GC по ref-count/TTL |
| Тикеты | 24 месяца | архив |
| Аудит модерации | 5 лет (закон) | архив |
| Удалённый аккаунт | 30 дней grace | каскадное удаление |

**GDPR-экспорт:** `GET /v1/account/export` — асинхронная задача, ZIP с JSON + медиа; ссылка на 24 часа. Для E2EE — только то, что есть на сервере (конверты), плюс клиент может экспортировать локальную БД.

---

## 11. Миграции

- Только вперёд (`up`), `down` — для локальной разработки.
- Каждая миграция идемпотентна и не блокирует таблицы надолго (`CREATE INDEX CONCURRENTLY`, `ADD COLUMN ... DEFAULT` с осторожностью).
- Проверка в CI: применение на пустой БД + на снапшоте прод-схемы.
- `schema_migrations` — goose.
- Запрещено: `DROP TABLE` без ADR, изменение типа с перезаписью на большой таблице без окна.

### 11.1. Журнал схемы

| Версия | Что добавила |
|---|---|
| 0016 | `users.avatar_media_id` → FK на `feed_media`, `users.username_changed_at`; `chat_members.pinned_at`, `chat_members.muted_until`; таблица `message_reactions`; SQL-функция `nexus_reserved_username(text)` |

Функция `nexus_reserved_username()` живёт в БД, а не только в Go, потому что правило про служебные имена — инвариант данных, а не удобство одного хендлера: прямой `INSERT` из консоли не должен уметь занять `@admin`. Она `IMMUTABLE` и сравнивает нормализованное имя (нижний регистр, вырезаны все не-буквы и не-цифры), поэтому `Nexus`, `n_exus` и `ne-xus` одинаково считаются занятыми.

Тело функции обёрнуто в `-- +goose StatementBegin/End`: goose режет файл по точкам с запятой и без этого разваливает `CREATE FUNCTION` на куски.

---

## 12. Что не хранится в БД

| Данные | Где |
|---|---|
| Файлы/медиа | S3 |
| Ключи устройств (приватные) | только устройства |
| Публичные ключи | `device_keys` (небольшая таблица, не в этом документе) |
| Сессии WS | память процесса (при нескольких узлах — Redis) |
| Rate limit counters | Redis (или память на одном узле) |
| Поиск (позже) | OpenSearch |

---

## 13. Проверка перед Stage 2

- [ ] Все таблицы создаются на пустой БД, миграции идемпотентны.
- [ ] `EXPLAIN ANALYZE` для 8 запросов из раздела 9 на 1M строк.
- [ ] Бенчмарк `chat_seq` (ADR-0004).
- [ ] Тест: одновременная отправка 100 сообщений в один чат — нет дублей `chat_seq`.
- [ ] Restore из бэкапа + проверка целостности.
