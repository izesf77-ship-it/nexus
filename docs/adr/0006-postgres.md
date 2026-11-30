# ADR-0006: PostgreSQL как единственная БД на старте

- **Статус:** accepted
- **Дата:** 2026-11-30

## Контекст
Нужны транзакции, сложные выборки (чаты, права), поиск, JSONB, работа на одном VPS.

## Решение
PostgreSQL 17, pgx/v5, sqlc, goose. Никаких MongoDB/Cassandra/Kafka на старте.

## Обоснование
- ACID для сообщений/outbox/счетчиков.
- JSONB для payload, FTS/trigram для поиска.
- Один процесс, простые бэкапы (pgBackRest/WAL-G).
- Опыт mytelegram (MongoDB read models) и ferrite (Cassandra) показывает цену ранней распределённости.

## Альтернативы
- **MongoDB:** слабее транзакции/join, сложнее консистентность.
- **Cassandra:** eventual consistency, тяжело на одном узле.
- **SQLite:** не для сервера.

## Последствия
- Вертикальное масштабирование до сотен тысяч MAU; затем read-replica/партиционирование.
