# Outbox Maintenance and Reliability (Stage 3, Task 6)

**Код:** `internal/poc/delivery/maintenance.go`, `outbox_stats.go`, `api_admin.go`
**Миграция:** `migrations/0005_outbox_acked_index.up.sql`
**Тесты:** `maintenance_test.go` (6 тестов)
**Статус:** реализовано для MVP (один узел, PostgreSQL)

---

## 1. Политика хранения (зафиксирована)

| Состояние строки | Условие | Что делаем |
|---|---|---|
| `acked_at IS NOT NULL` | подтверждено клиентом | удаляем после `AckedRetention` (7 дней), батчами |
| `acked_at IS NULL`, `delivered_at IS NULL` | ещё не доставлено | **никогда не удаляем** |
| `acked_at IS NULL`, `delivered_at IS NOT NULL` | доставлено, не подтверждено | **никогда не удаляем** (нужно для sync) |
| `attempts >= 10`, `next_attempt_at` в будущем | «припарковано» | не удаляем; показываем как stuck head |

Удаление возможно **только** для подтверждённых строк, и predicate
`acked_at IS NOT NULL AND acked_at < cutoff` находится в самом `DELETE`.
Ошибка в коде не сможет удалить неподтверждённое сообщение.

### 1.1. Почему не удаляем «давно офлайн» устройства

Неподтверждённая очередь — единственная копия событий для устройства. Пока
устройство не подтвердило, удаление означает потерю сообщений при возврате.
Поэтому вместо удаления:

- считаем backlog по устройству;
- поднимаем алерт при `pending > MaxPendingPerDev` (10 000);
- показываем диагностику оператору;
- ограничиваем fan-out/retry (backoff), но не данные.

Жёсткий предел на устройство (отказ в новых сообщениях) **не вводится**:
это продуктовое решение, требующее отдельного ADR.

## 2. Реализация

```go
type MaintenanceConfig struct {
    AckedRetention   time.Duration // 7d
    BatchSize        int           // 1000
    MaxBatches       int           // 20 (граница работы за проход)
    MaxPendingPerDev int           // 10000
    StuckAfter       time.Duration // 10m
    MaxAttempts      int           // 10
}
```

`RunOnce`:

1. Цикл `DELETE ... WHERE ctid IN (SELECT ctid ... LIMIT BatchSize)` до
   `MaxBatches` или пока батч не станет меньше лимита.
2. `OutboxStats`: total / pending / delivered-unacked / acked, возраст самой
   старой неподтверждённой строки, максимальный backlog устройства.
3. `BacklogDevices`: устройства с `pending > threshold`.
4. `StuckHeads`: голова очереди устройства с `attempts >= MaxAttempts` и
   `next_attempt_at` старше `StuckAfter`.
5. Отчёт `MaintenanceReport` (JSON) + WARN-лог при проблемах.

Периодический запуск: `maintenance.Run(ctx, 15*time.Minute)` в `poc-delivery`.

## 3. Метрики

`GET /poc/v1/dev/metrics` (dev/admin, Prometheus text):

```
nexus_outbox_rows{state="pending"} N
nexus_outbox_rows{state="delivered_unacked"} N
nexus_outbox_rows{state="acked"} N
nexus_outbox_oldest_pending_seconds N
nexus_outbox_max_device_backlog N
nexus_dispatcher_claimed_total N
nexus_dispatcher_delivered_total N
nexus_dispatcher_retried_total N
```

В production этот эндпоинт должен жить на внутреннем admin-порту, а не на
публичном API (сейчас он dev-only).

## 4. Диагностика

`GET /poc/v1/dev/outbox/{device_id}`:

```json
{
  "device_id": "...",
  "head_seq": 42,
  "head_age_seconds": 312.5,
  "head_attempts": 7,
  "pending": 120,
  "acked": 900,
  "last_acked_seq": 40,
  "last_seen_at": "..."
}
```

`POST /poc/v1/dev/maintenance/run` — ручной проход (dev-only).

## 5. Тесты (6)

| Тест | Проверяет |
|---|---|
| `TestGCDeletesOnlyOldAcknowledgedRows` | удаляется только старый acked; unacked остаётся |
| `TestGCIsBatched` | батчи 2 → 5 строк за 3+ батча |
| `TestBacklogIsReportedButNotDeleted` | 12 pending, порог 10 → отчёт, 0 удалений |
| `TestStuckHeadIsReported` | attempts=10 → stuck head с seq/attempts |
| `TestOutboxMetricsEndpoint` | Prometheus-текст с gauges/counters |
| `TestDeviceDiagnosticsEndpoint` | head_seq/age/pending |

## 6. Ограничения

| # | Ограничение |
|---|---|
| O1 | Нет snapshot: клиент, отсутствовавший дольше retention, не догонит без полной перезагрузки |
| O2 | Нет GC «припаркованных» строк: они остаются навсегда (по дизайну), нужен ручной разбор |
| O3 | Backlog не ограничивает fan-out: одно «мёртвое» устройство может копить очередь |
| O4 | Метрики считаются SQL-запросами на scrape; при большом объёме нужен materialized counter |
| O5 | Один dispatcher-процесс; нет распределённой аренды (lease) между узлами |
| O6 | Нет алертов в Prometheus Alertmanager (только WARN-лог и JSON-отчёт) |
| O7 | `ctid`-батчи чувствительны к bloat; при больших объёмах нужен `VACUUM`/партиционирование |

## 7. Следующие шаги

1. Snapshot endpoint и политика «давно отсутствовавших» устройств (ADR).
2. Prometheus-метрики через `prometheus/client_golang` (счётчики в памяти + gauges).
3. Лимит backlog на устройство с продуктовым решением (не удалять, а
   сигнализировать пользователю «устройство давно не синхронизировалось»).
4. Партиционирование `device_outbox` по времени/устройству при росте.
