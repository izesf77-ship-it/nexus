# NEXUS на VPS: как развёрнут сервер и как его обслуживать

Живой стенд для закрытого теста. Не production-кластер: одна машина, один
PostgreSQL, бэкап в локальный каталог.

## Что где

| Параметр | Значение |
|---|---|
| IP | `85.198.71.15` |
| Домен API | `85-198-71-15.sslip.io` (временный, без покупки домена) |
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
NEXUS_DOMAIN=85-198-71-15.sslip.io
```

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
  -f channel=dev -f api_url=https://85-198-71-15.sslip.io
```

Адрес компилируется в `BuildStamp.apiURL`; `verify-ipa.sh` проверяет, что
строка присутствует в бинарнике, иначе сборка не публикуется.

## Ограничения стенда

- Домен `sslip.io` — временный. Для постоянного адреса нужен свой домен с
  A-записью на `85.198.71.15`; менять только `NEXUS_DOMAIN` в `.env`.
- Нет rate limiting на `/v1/auth/login`: каждая попытка — 64 МБ Argon2id.
- Recovery key не восстанавливает аккаунт на новом устройстве.
- Нет удаления аккаунта и модерации.
- Бэкапы не вывозятся за пределы машины.
