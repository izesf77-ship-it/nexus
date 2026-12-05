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

Обновлено 2026-12-05, ветка `stage4-5`.

| Параметр | Значение |
|---|---|
| Коммит | `63f94a9` |
| Схема | 15 (`0015_receipts`), применена сервисом `migrate` |
| Сборка iOS | build 6101, коммит `05c1b06` (последний коммит, менявший iOS) |
| Таблиц ленты | 15 |
| Дамп перед миграцией | `/var/backups/nexus/nexus-20261205T192455Z.dump` |
| Образы | `nexus-api` и `nexus-migrate` собраны на сервере из этого коммита |

Проверено после деплоя:

| Что | Результат |
|---|---|
| `GET /healthz` | 200 |
| `GET /v1/feed/for-you` без токена | 401 |
| `GET /v1/feed/no-such-route` | 404 |
| Пост → лента → лайк → закладка → ветка до 3 уровня | 201/200/200/200/201; четвёртый уровень — `thread_too_deep` |
| `reason` у нового поста без реакций | `Свежий пост` |
| Удаление поста | 204, повторное чтение — 404 |
| `users` / `posts` после проверки | 3 / 0 — тестовый зонд удалён каскадом |
| `delivery_state` после миграции | таблица создана; заполняется ACK-ом устройства |
| Путь send → sync → ack → read → `peer_*_seq` | пройден интеграционным тестом `TestReadReceiptsReachTheSender` |

## Ограничения стенда

- Смена `NEXUS_DOMAIN` перевыпускает сертификат; старый адрес после этого
  перестаёт отвечать, и установленные сборки нужно обновить.
- Нет rate limiting на `/v1/auth/login`: каждая попытка — 64 МБ Argon2id.
- Recovery key не восстанавливает аккаунт на новом устройстве.
- Нет удаления аккаунта; модерация есть, но без админ-интерфейса — только API.
- Бэкапы не вывозятся за пределы машины.
