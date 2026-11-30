# Session Implementation

- Access: opaque 32B, SHA-256 в БД, TTL 15 мин.
- Refresh: opaque 32B, TTL 60 дней, одноразовый, ротация, reuse => отзыв сессии + critical event.
- WS ticket: 16B, TTL 60 c, одноразовый (ConsumeWSTicket атомарно).
- Отзыв сессии/всех сессий, список, logout.
- Тесты: 6 (rotation, reuse, expiry, revoke, ticket, unknown tokens).

Ограничения: rate limiting нет; аудит-события пишутся, UI истории сессий отсутствует.
