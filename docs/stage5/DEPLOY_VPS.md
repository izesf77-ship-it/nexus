# NEXUS на VPS: как развёрнут сервер и как его обслуживать

Живой стенд для закрытого теста. Не production-кластер: одна машина, один
PostgreSQL, бэкап в локальный каталог.

## Что где

| Параметр | Значение |
|---|---|
| IP | `85.198.71.15` |
| Домен API | `nexus.valhalla.zoomix-one.ru` (A-запись → `85.198.71.15`) |
| ОС | Ubuntu 22.04.5 LTS, KVM, 2 vCPU, 3.9 ГБ RAM, 39 ГБ SSD, swap 2 ГБ |
| Каталог | `/opt/nexus/repo` — git-клон, `/opt/nexus/.env` — секреты (0600) |
| Compose | `deploy/docker/compose.prod.yml`, project name `nexus` |
| Контейнеры | `nexus-postgres-1`, `nexus-api-1`, `nexus-caddy-1`, `nexus-migrate-1` |
| Доступ | только SSH-ключ, пароль root отключён, fail2ban включён |
| Порты | 22, 80, 443 (ufw). 5432 и 8080 наружу не публикуются |

Caddy — единственная точка входа: терминирует TLS сертификатом Let's Encrypt и
проксирует на `api:8080` внутри compose-сети. WebSocket (`/v1/ws`) проходит
через него без дополнительной настройки.

## Раскладка секретов

`/opt/nexus/.env` (в git не попадает):

```
POSTGRES_USER=nexus
POSTGRES_PASSWORD=<32 символа>
POSTGRES_DB=nexus
NEXUS_DATABASE_URL=postgres://nexus:<пароль>@postgres:5432/nexus?sslmode=disable
NEXUS_DOMAIN=nexus.valhalla.zoomix-one.ru

# Почта: без неё регистрация отвечает 503 email_unavailable
NEXUS_EMAIL_PROVIDER=smtp
NEXUS_EMAIL_FROM=nexus@zoomix-one.ru
NEXUS_EMAIL_FROM_NAME=NEXUS
NEXUS_SMTP_HOST=smtp.beget.com
NEXUS_SMTP_PORT=465
NEXUS_SMTP_TLS=tls
NEXUS_SMTP_USERNAME=nexus@zoomix-one.ru
NEXUS_SMTP_PASSWORD=<пароль ящика>

# Без стабильного pepper все ожидающие коды умирают при рестарте
NEXUS_OTP_PEPPER=<openssl rand -base64 32>

# Административный контур: модерация и рассылки в официальный канал.
# Пустое значение не «открывает доступ без токена», а убирает маршруты
# целиком: /v1/admin/* начинают отвечать 404.
NEXUS_ADMIN_TOKEN=<openssl rand -base64 32>
```

Почта должна быть на домене, который обслуживает сам провайдер отправки:
Beget отказывает в `MAIL FROM` для доменов с чужими MX (`550 ... only domains
with BeGet MX records`), даже если ящик существует и пароль верный. Поэтому
`zoomix.ru` (MX → ImprovMX) для отправки не годится, а `zoomix-one.ru`
(MX → Beget) — годится. Сервер умеет `AUTH LOGIN`, `PLAIN` и `CRAM-MD5` и
выбирает механизм из ответа EHLO.

Compose читает его через `--env-file`, а не из каталога проекта: файл лежит
рядом с клоном, а не внутри него, поэтому `git clean` его не тронет.

## Обслуживание

```bash
cd /opt/nexus/repo

# статус
docker compose --env-file /opt/nexus/.env -f deploy/docker/compose.prod.yml ps

# логи
docker compose --env-file /opt/nexus/.env -f deploy/docker/compose.prod.yml logs -f api

# обновление кода
git pull --ff-only
docker compose --env-file /opt/nexus/.env -f deploy/docker/compose.prod.yml up -d --build

# перезапуск без пересборки
docker compose --env-file /opt/nexus/.env -f deploy/docker/compose.prod.yml restart api
```

Миграции выполняет one-shot сервис `migrate` при каждом `up`: API не стартует,
пока схема не накатана (`depends_on: service_completed_successfully`).

## Бэкап

`/usr/local/bin/nexus-backup` (копия `deploy/scripts/backup.sh`), cron в
`/etc/cron.d/nexus-backup` — каждый день в 04:15 UTC. Дампы в
`/var/backups/nexus`, хранятся 14 дней, каждый проверяется `pg_restore -l`.

Восстановление:

```bash
docker compose --env-file /opt/nexus/.env -f deploy/docker/compose.prod.yml stop api
docker exec -i nexus-postgres-1 pg_restore -U nexus -d nexus --clean --if-exists \
  < /var/backups/nexus/nexus-<timestamp>.dump
docker compose --env-file /opt/nexus/.env -f deploy/docker/compose.prod.yml start api
```

Дампы лежат на том же диске, что и база: от потери сервера это не спасает.
Перед публичным запуском нужно вывозить их в S3 или на другую машину.

## Сборка приложения под этот сервер

```bash
gh workflow run ios-unsigned-ipa.yml --ref stage4-5 \
  -f channel=dev -f api_url=https://nexus.valhalla.zoomix-one.ru
```

Адрес компилируется в `BuildStamp.apiURL`; `verify-ipa.sh` проверяет, что
строка присутствует в бинарнике, иначе сборка не публикуется.

## Состояние стенда

Обновлено 2026-12-06, ветка `stage4-5`.

| Параметр | Значение |
|---|---|
| Коммит | `514a5a3` — группы, стикеры из фото, удаление чата (`5043d3b` — правка Swift-компиляции, сервер не меняет) |
| Схема | 16 (`0016_profile_and_message_actions`), применена сервисом `migrate` |
| Сборка iOS | build 6901, коммит `5043d3b`, sha256 `eec03c69…3d696a76` |
| Новые таблицы | `message_reactions` |
| Новые колонки | `users.avatar_media_id` (FK), `users.username_changed_at`, `chat_members.pinned_at`, `chat_members.muted_until` |
| Дамп перед миграцией | `/var/backups/nexus/nexus-20261206T052954Z.dump` |
| Образы | `nexus-api` и `nexus-migrate` собраны на сервере из `514a5a3` |

Проверено после деплоя:

| Что | Результат |
|---|---|
| `GET /healthz` | 200 |
| `goose_db_version` | 16 |
| `POST /v1/users/me/avatar` без токена | 401 (маршрут есть, а не 404) |
| `PATCH /v1/chats/{id}` без токена | 401 |
| `PUT /v1/chats/{id}/messages/{mid}/reaction` без токена | 401 |
| `POST /v1/chats/group` без токена | 401 |
| `GET /v1/chats/{id}/members` без токена | 401 |
| `POST /v1/chats/{id}/members` без токена | 401 |
| `POST /v1/chats/{id}/members/{uid}/remove` без токена | 401 |
| `DELETE /v1/chats/{id}` без токена | 401 |

Стикеры серверу не видны: это обычное вложение `kind=image` с пометкой
`sticker` внутри MLS-конверта, поэтому новых маршрутов и таблиц под них нет.

## Что даёт схема 16

Миграция аддитивная: ни одна существующая строка не переписывается, поэтому
откат приложения на предыдущий образ оставляет БД рабочей — старый код просто
не читает новые колонки.

`avatar_media_id` получил настоящий внешний ключ на `feed_media` с
`ON DELETE SET NULL`: удаление медиа не должно оставлять пользователя со
ссылкой в пустоту. `nexus_reserved_username()` — SQL-функция, а не только
проверка в Go, чтобы служебное имя нельзя было занять прямым `INSERT`.

## Ограничения стенда

- Смена `NEXUS_DOMAIN` перевыпускает сертификат; старый адрес после этого
  перестаёт отвечать, и установленные сборки нужно обновить.
- Нет rate limiting на `/v1/auth/login`: каждая попытка — 64 МБ Argon2id.
- Recovery key не восстанавливает аккаунт на новом устройстве.
- Нет удаления аккаунта; модерация есть, но без админ-интерфейса — только API.
- Бэкапы не вывозятся за пределы машины.
