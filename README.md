# NEXUS

Независимый мессенджер: собственный протокол, собственная инфраструктура, E2EE, поддержка пользователей как продукт.

**Статус:** Stage 4–5. Backend MVP (auth, чаты, сообщения, sync, вложения) и iOS-клиент с E2EE на MLS.
Клиент: светлая тема по умолчанию, локальный кэш, черновики, статусы доставки, устройства.
Что закрыто и что осталось — [`docs/stage5/IOS_UI_REWORK.md`](docs/stage5/IOS_UI_REWORK.md).

---

## Документы

| Документ | Содержание |
|---|---|
| [RESEARCH.md](RESEARCH.md) | Stage 0: карта репозиториев, сравнение серверов/клиентов, лицензии, выводы |
| [ARCHITECTURE.md](ARCHITECTURE.md) | модули, потоки, стек, границы масштабирования |
| [PROTOCOL.md](PROTOCOL.md) | контракт: REST, WSS, seq/ack, sync, E2EE-конверт |
| [DATABASE.md](DATABASE.md) | схема PostgreSQL, индексы, retention |
| [API.md](API.md) | HTTP API v1 |
| [SECURITY.md](SECURITY.md) | криптография, ключи, защита приложения |
| [THREAT_MODEL.md](THREAT_MODEL.md) | активы, акторы, STRIDE, остаточные риски |
| [INFRASTRUCTURE.md](INFRASTRUCTURE.md) | VPS, бэкапы, мониторинг, runbooks |
| [LICENSES.md](LICENSES.md) | лицензионная политика и матрица |
| [ROADMAP.md](ROADMAP.md) | этапы, вехи, критерии выхода |
| [docs/adr/](docs/adr/) | Architecture Decision Records |
| [docs/stage2/](docs/stage2/) | Stage 2: POC доставки, MLS-ядра, интеграция, результаты |
| [docs/stage3/](docs/stage3/) | Stage 3: persistent MLS, группы, вложения, сессии, безопасность |
| [docs/stage5/IOS_BUILDS.md](docs/stage5/IOS_BUILDS.md) | iOS: идентификаторы сборок, версии, проверка IPA и артефакты |

---

## Принципы

1. Собственный протокол — не MTProto, не клон Telegram.
2. E2EE на MLS (OpenMLS, MIT); сервер не видит открытый текст.
3. Модульный монолит на Go + PostgreSQL; никакой преждевременной распределённости.
4. Только лицензионно чистый код (Apache-2.0/MIT/BSD); GPL/AGPL — запрещены.
5. Поддержка, апелляции и прозрачность — часть продукта, а не прикрученный helpdesk.

---

## Быстрый старт (dev)

Требуется Go 1.24+ и Docker.

```bash
cp .env.example .env
docker compose -f deploy/docker/compose.dev.yml up -d postgres minio
go install github.com/pressly/goose/v3/cmd/goose@latest
make migrate-up
make run
curl -s localhost:8080/healthz
curl -s localhost:8080/v1/config
```

## Структура

```
cmd/nexusd/            сервер
internal/platform/     конфиг, HTTP, версия
internal/<module>/     бизнес-модули (Stage 2)
migrations/            SQL-миграции (goose)
deploy/docker/         Dockerfile и compose
docs/adr/              решения
```

## Тесты

```bash
make test        # unit
make test-race   # race detector
make test-e2e    # сервер + Postgres + WS + настоящий MLS (нужна БД и Rust)
make lint
```

## Лицензия

Проприетарный код. Все права защищены. Сторонние компоненты — согласно [LICENSES.md](LICENSES.md) и `NOTICE`.
