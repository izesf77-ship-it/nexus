# NEXUS — Infrastructure & Operations

**Версия:** 0.1
**Дата:** 2026-11-30
**Принцип:** минимально достаточно, с явными триггерами роста. Никакого Kubernetes «на всякий случай».
**Связанные документы:** `ARCHITECTURE.md`, `SECURITY.md`, `ROADMAP.md`

---

## 1. Целевая топология MVP

```mermaid
flowchart TB
  DNS[Cloudflare DNS] --> CADDY[Caddy :443]
  CADDY --> APP[nexusd :8080]
  CADDY --> WS[nexusd WS :8080]
  APP --> PG[(PostgreSQL 17 :5432)]
  APP --> S3[(S3: R2/B2/MinIO)]
  APP --> REDIS[(Redis :6379 — опционально)]
  APP --> PUSH[APNs / FCM]
  PROM[Prometheus] --> APP
  PROM --> PG
  GRAF[Grafana] --> PROM
  LOKI[Loki] --> APP
  BK[pgBackRest + restic] --> OBJ[(Offsite bucket)]
```

Один VPS. Всё, кроме S3 и push, — на нём. Мониторинг может жить на том же узле (риск: падение узла = нет алертов) — поэтому **внешний uptime-чек** (UptimeRobot/Better Stack free) обязателен.

---

## 2. Железо и провайдеры

### 2.1. Стартовая конфигурация

| Ресурс | Значение | Комментарий |
|---|---|---|
| vCPU | 8 (shared) | Go + PostgreSQL + Caddy |
| RAM | 16 GB | PostgreSQL 8 GB shared_buffers, остальное — app/OS |
| Диск | 320 GB NVMe | БД + WAL + логи; медиа — в S3 |
| Трафик | 20 TB | WS-трафик небольшой, медиа — через S3/CDN |
| Локация | EU (Германия/Финляндия) | GDPR, latency для EU |
| ОС | Ubuntu 24.04 LTS | security-обновления до 2029 |

**Провайдеры:** Hetzner (CX42/CCX13, ~€30–50/мес), OVH, Scaleway. Hetzner — оптимальное соотношение цена/качество в EU; альтернатива — Netcup.

### 2.2. S3

| Провайдер | Плюсы | Минусы |
|---|---|---|
| Cloudflare R2 | нет egress-платы, S3 API | цена хранения выше |
| Backblaze B2 | дешёвое хранение | egress платный (но есть free tier) |
| MinIO на VPS | полный контроль | диск VPS, бэкапы, ops |

**Решение:** R2 для продакшена (нет egress), MinIO — для dev/staging и как fallback для self-hosted.

### 2.3. Стоимость (оценка, EUR/мес)

| Статья | Сумма |
|---|---|
| VPS 8/16/320 | 35–50 |
| S3 (100 GB + трафик) | 5–15 |
| Offsite backup (200 GB) | 3–6 |
| Домен | ~1 |
| Email (транзакционный) | 0–10 |
| Мониторинг (free tier) | 0 |
| **Итого** | **~45–80** |

Резерв на пики/тесты: до €120.

---

## 3. Сеть и edge

- **DNS:** Cloudflare (proxy выключен для WS или включён с поддержкой WebSocket — проверить; при проблемах — DNS-only для `ws.`).
- **TLS:** Caddy + Let's Encrypt (авто-обновление), TLS 1.3, HSTS, OCSP stapling.
- **Firewall (nftables/ufw):** входящие 80/443; SSH — только с admin-IP (или Tailscale); остальное DROP.
- **fail2ban:** SSH, Caddy 401/429.
- **Rate limit на edge:** Caddy `rate_limit` (грубый), детальный — в приложении.
- **DDoS:** Cloudflare proxy + лимиты; при атаке — «under attack mode».
- **SSH:** только ключи Ed25519, `PermitRootLogin no`, отдельный sudo-пользователь `deploy`.

---

## 4. Сервисы и раскладка

### 4.1. systemd (рекомендуется для MVP)

| Unit | Что |
|---|---|
| `nexusd.service` | основной сервер (Restart=always, LimitNOFILE=65535) |
| `caddy.service` | edge |
| `postgresql.service` | БД |
| `redis.service` | опционально |
| `nexus-backup.timer` | ежедневный бэкап |
| `nexus-gc.timer` | очистка outbox/медиа |
| `node_exporter`, `postgres_exporter` | метрики |

Пример `nexusd.service`:

```ini
[Unit]
Description=NEXUS server
After=network-online.target postgresql.service
Wants=network-online.target

[Service]
Type=simple
User=nexus
Group=nexus
EnvironmentFile=/etc/nexus/nexus.env
ExecStart=/usr/local/bin/nexusd -config /etc/nexus/config.yaml
Restart=always
RestartSec=2
LimitNOFILE=65535
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=/var/lib/nexus
CapabilityBoundingSet=

[Install]
WantedBy=multi-user.target
```

### 4.2. Docker Compose (dev/staging)

`deploy/docker/compose.yaml`: `postgres:17`, `minio`, `caddy`, `nexusd`, `prometheus`, `grafana`, `loki`. Прод — systemd (проще бэкапить и отлаживать), но допускается compose с hardened-настройками.

### 4.3. Конфигурация

`/etc/nexus/config.yaml` + `/etc/nexus/nexus.env` (секреты, 600). Приоритет: env > файл. Валидация на старте (fail fast), `nexusctl config check`.

---

## 5. PostgreSQL

### 5.1. Настройки (16 GB RAM)

```
shared_buffers = 4GB
effective_cache_size = 12GB
work_mem = 32MB
maintenance_work_mem = 512MB
max_connections = 100
wal_level = replica
max_wal_size = 4GB
checkpoint_timeout = 15min
random_page_cost = 1.1        # NVMe
effective_io_concurrency = 200
log_min_duration_statement = 500ms
log_lock_waits = on
```

Пул приложения: pgxpool, max 25 соединений (не 100), таймауты.

### 5.2. Роли

| Роль | Права |
|---|---|
| `nexus_app` | SELECT/INSERT/UPDATE/DELETE на схему `public`, без DDL |
| `nexus_migrator` | DDL (используется только при миграции) |
| `nexus_backup` | `pg_read_all_data`, replication |
| `nexus_readonly` | только чтение (аналитика) |

### 5.3. Расширения

`pg_trgm`, `pgcrypto` (если нужно), `citext` (опционально). Никаких неподдерживаемых форков.

---

## 6. Бэкапы и восстановление

### 6.1. Схема 3-2-1

1. **Непрерывный WAL-архив** → S3 (`pgBackRest` или `WAL-G`), каждые 60 с.
2. **Ежедневный full backup** (pgBackRest) → S3 + локальный диск (быстрый restore).
3. **Еженедельная копия** → offsite (другой провайдер/регион), immutable (object lock).
4. **Медиа:** S3 уже реплицируется провайдером; критичные метаданные — в БД.

### 6.2. RPO/RTO

| Метрика | Цель | Как |
|---|---|---|
| RPO | ≤ 5 мин | WAL-архив |
| RTO | ≤ 1 ч | restore full + WAL, проверенный runbook |
| Retention | 14 дней full, 30 дней WAL | политика |

### 6.3. Проверка

- **Ежемесячно:** restore на чистом VPS (или в Docker), `pg_amcheck`, сравнение количества строк по ключевым таблицам, запуск smoke-тестов.
- **Ежеквартально:** учебная тревога «потеря узла» с замером времени.
- Результат — в `docs/runbooks/restore-drill.md`.

### 6.4. Секреты бэкапов

Ключи шифрования бэкапов — **не на том же узле** (иначе ransomware/компрометация). Хранить в менеджере секретов + бумажная копия у основателя.

---

## 7. Мониторинг и логи

### 7.1. Метрики (Prometheus)

| Метрика | Алерт |
|---|---|
| `up{job="nexusd"}` | down 1 мин → critical |
| HTTP 5xx rate | > 1% 5 мин → warning, > 5% → critical |
| p95 latency API | > 500 мс 10 мин → warning |
| WS connections | резкое падение > 30% → warning |
| `pg_stat_activity` waiting locks | > 5 1 мин → warning |
| disk usage | > 80% → warning, > 90% → critical |
| backup age | > 26 ч → critical |
| replication/WAL lag | > 5 мин → critical |
| outbox backlog | > 10k 5 мин → warning |
| push failures | > 5% 15 мин → warning |

### 7.2. Логи

- JSON, stdout → journald → Loki (или Vector → S3).
- Поля: `ts`, `level`, `request_id`, `user_id_hash`, `route`, `status`, `latency_ms`, `err_code`.
- **Запрещено:** тела сообщений, токены, телефоны/email, полные IP.
- Retention: 14 дней hot, 90 дней cold.
- Аудит-логи (админ/модерация) — отдельный поток, append-only, 5 лет.

### 7.3. Трассировка

OpenTelemetry, sampling 10% (ошибки — 100%), экспорт в Tempo/Jaeger (опционально) или в Loki через exemplars. Не блокирует запросы.

### 7.4. Внешний uptime

Better Stack/UptimeRobot: `GET /healthz` каждые 60 с, TLS-срок, DNS. Алерт в Telegram/email.

---

## 8. CI/CD

### 8.1. Пайплайн (GitHub Actions)

1. `lint`: gofmt, go vet, staticcheck, golangci-lint.
2. `test`: unit + integration (Postgres service container), race detector.
3. `security`: `govulncheck`, `go-licenses check`, secret scan (gitleaks), dependency review.
4. `build`: Docker image (multi-stage, distroless/alpine), SBOM (syft).
5. `migrate-check`: миграции на пустой БД + на снапшоте.
6. `deploy-staging`: на staging по тегу.
7. `deploy-prod`: вручную (approval), blue-green или rolling.

### 8.2. Деплой

- Артефакт: образ в GHCR + бинарник (для systemd).
- Деплой: `nexusctl deploy` (скачать, проверить подпись, остановить, мигрировать, запустить, health-check, откат при ошибке).
- Миграции — отдельным шагом, с блокировкой на время (advisory lock).
- Откат: предыдущий бинарник + обратная миграция (если безопасна) или restore.

### 8.3. Секреты CI

GitHub Secrets / OIDC; никаких долгоживущих SSH-ключей в репозитории; deploy-ключ с ограничением по IP и команде.

---

## 9. Окружения

| Окружение | Где | Данные |
|---|---|---|
| dev | локально (docker compose) | сид-данные, dev-ключи |
| staging | отдельный маленький VPS (2/4/80) | анонимизированные копии, те же миграции |
| prod | основной VPS | реальные |

Правило: staging максимально похож на prod (та же версия PG, те же лимиты), но без реальных данных.

---

## 10. Runbooks

### 10.1. Деплой

```bash
# 1. проверить здоровье
curl -fsS https://api.nexus.chat/readyz
# 2. бэкап (автоматически перед миграцией)
nexusctl backup --tag pre-deploy
# 3. миграции
nexusctl migrate up
# 4. новый бинарник
systemctl stop nexusd && install -m755 nexusd /usr/local/bin/nexusd && systemctl start nexusd
# 5. проверка
curl -fsS https://api.nexus.chat/readyz && journalctl -u nexusd -n 50
```

### 10.2. Откат

1. Остановить, вернуть предыдущий бинарник.
2. Если миграция несовместима — restore из pre-deploy бэкапа (окно).
3. Проверить `/readyz`, ключевые метрики.

### 10.3. Восстановление БД

```bash
systemctl stop nexusd
pgbackrest --stanza=nexus --delta restore
pgbackrest --stanza=nexus archive-get ...   # при необходимости
systemctl start nexusd
```

### 10.4. Диск заполнен

1. `du -sh /var/lib/postgresql/*` — найти.
2. Очистить WAL (после проверки бэкапа), старые логи, `device_outbox` (GC).
3. Расширить диск (провайдер), `resize2fs`.
4. Алерт: > 80% — план, > 90% — инцидент.

### 10.5. Компрометация

1. Изолировать узел (сеть), сохранить логи.
2. Отозвать все сессии/ключи (forced logout), сменить секреты.
3. Восстановить из чистого бэкапа, проверить целостность.
4. Уведомить пользователей/регулятора (GDPR 72 ч).
5. Постмортем.

### 10.6. Ротация секретов

| Секрет | Периодичность |
|---|---|
| S3 keys | 90 дней |
| SMTP | 90 дней |
| APNs key | 180 дней |
| phone_hash pepper | 365 дней (двойной хеш) |
| DB passwords | 90 дней |
| Deploy keys | 90 дней |

---

## 11. Масштабирование

| Триггер | Действие |
|---|---|
| CPU > 70% устойчиво | вертикально (16→32 GB), затем горизонтально |
| WS > 10k | отдельный WS-узел + Redis/NATS |
| БД > 500 GB | выделенный DB-сервер, затем партиционирование |
| p95 API > 500 мс | профилирование, индексы, кэш |
| Медиа-трафик > 1 TB/мес | CDN перед S3 |
| Несколько регионов | read-replica + geo-DNS (позже) |

---

## 12. Чек-лист запуска

- [ ] DNS, TLS, HSTS, firewall, fail2ban настроены.
- [ ] systemd-юниты с ограничениями, non-root.
- [ ] PostgreSQL: роли, настройки, WAL-архив.
- [ ] Бэкап: full + WAL + offsite, restore проверен.
- [ ] Мониторинг: метрики, алерты, внешний uptime.
- [ ] Логи: JSON, без PII, retention.
- [ ] CI: lint/test/security/build/deploy.
- [ ] Секреты: env/менеджер, не в Git.
- [ ] Runbooks: deploy, rollback, restore, incident.
- [ ] Staging существует и обновляется.
