# Session Management (Stage 3, Task 5)

**Статус:** дизайн зафиксирован в ADR-0012 (proposed). Реализация — Stage 4.
**Текущее состояние:** HMAC-токен в POC (`internal/poc/delivery/token.go`),
это прототипная авторизация, а не production-сессии.

---

## 1. Что не так с HMAC-токеном

| Проблема | Следствие |
|---|---|
| Один самодостаточный токен на 24 часа | нельзя отозвать отдельную сессию до истечения |
| Нет refresh/ротации | долгоживущий секрет |
| Нет привязки к сессии (только device) | утечка токена = доступ до expiry |
| Нет reuse detection | кража refresh не детектируется |
| Нет истории входов/аудита | нельзя показать «активные сеансы» |
| Секрет в query string для WS | попадает в логи прокси |

## 2. Модель

### 2.1. Токены

| Токен | Формат | TTL | Хранение на сервере |
|---|---|---|---|
| Access | opaque 32 байта (base64url) | 15 минут | SHA-256(token) в `sessions` |
| Refresh | opaque 32 байта | 60 дней | SHA-256(token) в `refresh_tokens` |
| WS ticket | opaque 16 байт | 60 секунд, одноразовый | SHA-256 в `ws_tickets` |

- В access-токене нет полезной нагрузки (не JWT): сервер ищет хеш и получает
  `user_id`, `device_id`, `session_id`, `scopes`.
- Refresh одноразовый: при использовании помечается `used_at`, выпускается
  новый; повторное использование старого → отзыв сессии + security event.

### 2.2. Сессия

Сессия = (user, device, created_at, last_used_at, ip_hash, user_agent_hash,
revoked_at, reason). Одна активная сессия на устройство; переустановка
создаёт новую, старую можно отозвать.

### 2.3. Схема

```sql
CREATE TABLE sessions (
    id             text PRIMARY KEY,
    user_id        text NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    device_id      text NOT NULL REFERENCES devices(id) ON DELETE CASCADE,
    access_hash    bytea NOT NULL UNIQUE,
    access_expires timestamptz NOT NULL,
    created_at     timestamptz NOT NULL DEFAULT now(),
    last_used_at   timestamptz,
    ip_hash        bytea,
    ua_hash        bytea,
    revoked_at     timestamptz,
    revoked_reason text
);

CREATE TABLE refresh_tokens (
    id          text PRIMARY KEY,
    session_id  text NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
    token_hash  bytea NOT NULL UNIQUE,
    expires_at  timestamptz NOT NULL,
    used_at     timestamptz,
    replaced_by text,
    created_at  timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE security_events (
    id         bigserial PRIMARY KEY,
    user_id    text,
    device_id  text,
    kind       text NOT NULL,   -- login, refresh_reuse, revoke, ws_ticket...
    severity   text NOT NULL,   -- info, warning, critical
    ip_hash    bytea,
    metadata   jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_at timestamptz NOT NULL DEFAULT now()
);
```

`ip_hash`/`ua_hash` — HMAC с серверным pepper; открытые IP не хранятся.

## 3. Интерфейс

```go
type Service interface {
    CreateSession(ctx, userID, deviceID, meta) (Session, error)
    IssueAccess(ctx, refresh string) (AccessToken, error)   // rotate refresh
    Refresh(ctx, refresh string, meta) (Tokens, error)
    RevokeSession(ctx, sessionID, reason string) error
    RevokeAll(ctx, userID, reason string) error
    RevokeDevice(ctx, deviceID, reason string) error
    IssueWSTicket(ctx, sessionID) (string, error)
    ConsumeWSTicket(ctx, ticket string) (Claims, error)
    Introspect(ctx, access string) (Claims, error)
}
```

Middleware: `Authorization: Bearer <access>` → `Introspect` → claims; для WS —
одноразовый ticket в query (TTL 60 c), затем обычный канал.

## 4. Защита

| Угроза | Мера |
|---|---|
| Перебор refresh | rate limit по IP/устройству, 10/мин |
| Reuse украденного refresh | detection → отзыв сессии + critical event |
| Кража access | TTL 15 мин; отзыв сессии инвалидирует кэш |
| Фиксация сессии | токены выдаются только после auth; привязка к устройству |
| CSRF | нет cookie-аутентификации |
| Подмена устройства | device certificate (ADR-0011) |
| Утечка в логи | токены не логируются; query-токен только ticket TTL 60 c |
| Brute force логина | OTP 5 попыток, backoff, CAPTCHA (web), блокировка 15 мин |

## 5. Аудит

События: `login_success`, `login_failed`, `refresh_reuse`, `session_revoked`,
`device_revoked`, `ws_ticket_issued`, `suspicious_ip`. Показываются
пользователю в «Активные сеансы» (Stage 4).

## 6. Миграция с POC

1. Добавить таблицы (миграция).
2. `auth`-модуль выдаёт access/refresh; POC `IssueToken` удалить из
   production-пути (оставить только для тестов).
3. WS: заменить `?token=` на `?ticket=`; тесты обновить.
4. Устройства: при создании устройства создаётся сессия.

## 7. Блокеры

| # | Блокер |
|---|---|
| B1 | Нет модуля `auth` (OTP/passkey) — сессии нечем выдавать |
| B2 | Нет rate-limit middleware (Redis/память) |
| B3 | Нет admin-интерфейса «сеансы пользователя» |
| B4 | Нужно решение по восстановлению аккаунта (recovery key) |
| B5 | Нужны тесты на reuse detection и гонки refresh |

## 8. Что не делаем сейчас

- Не вводим обязательную регистрацию по телефону.
- Не выбираем JWT (нужен отзыв).
- Не храним открытые токены.
- Не делаем «бессрочные» сессии.
