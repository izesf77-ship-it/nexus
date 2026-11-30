# ADR-0012: Opaque access/refresh session tokens

- **Статус:** proposed (дизайн Stage 3; блокеры — отсутствие auth-модуля)
- **Дата:** 2026-11-30
- **Контекст:** Stage 2 использовал HMAC-токен на 24 часа: нельзя отозвать
  сессию, нет ротации, нет обнаружения кражи refresh.

## Решение

- Access: opaque 32 байта, TTL 15 минут, в БД только SHA-256.
- Refresh: opaque 32 байта, TTL 60 дней, одноразовый, ротация, reuse detection
  → отзыв сессии и critical security event.
- Refresh привязан к `session_id` и `device_id`; одна активная сессия на
  устройство.
- WS: одноразовый ticket (TTL 60 c) вместо access-токена в query.
- Сессии/события: таблицы `sessions`, `refresh_tokens`, `security_events`.
- IP/UA хранятся как HMAC-хеши, не открытым текстом.

## Почему не JWT

JWT нельзя отозвать до истечения без серверного blacklist; opaque-токен с
хешем в БД даёт немедленный отзыв и простую ротацию.

## Последствия

- Нужен `auth`-модуль (OTP/passkey) и rate-limit.
- Нужны тесты reuse detection и гонок refresh.
- POC HMAC-токен остаётся только в тестах.
- Продуктовое решение «не требовать телефон» сохраняется.
