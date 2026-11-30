# POC A — Message Delivery Engine

**Дата:** 2026-11-30
**Статус:** завершён, тесты и нагрузка выполнены
**Код:** `internal/poc/delivery/`, `cmd/poc-delivery`, `cmd/poc-load`
**Миграции:** `migrations/0002_poc_delivery.up.sql`, `0003_device_seq.up.sql`, `0004_outbox_claim_index.up.sql`
**Связанные документы:** `PROTOCOL.md`, `ARCHITECTURE.md`, `DATABASE.md`, ADR-0003, ADR-0004

---

## 1. Цель и границы

Доказать, что связка **Go + PostgreSQL 17 + WebSocket** обеспечивает надёжную доставку без потерь, дублей и нарушения порядка при:

- повторных запросах с тем же `client_msg_id`;
- обрыве WebSocket и восстановлении;
- перезапуске/падении процесса после коммита;
- нескольких устройствах одного пользователя;
- параллельной отправке.

**Вне границ:** реальная аутентификация (используется HMAC-токен), push, медиа, группы, горизонтальное масштабирование, GC outbox, снапшоты.

---

## 2. Архитектура POC

```
POST /poc/v1/chats/{id}/messages
        │  Bearer + X-Device-Id
        ▼
   authenticate (HMAC + devices.auth_token_hash)
        ▼
   validate (ULID chat, client_msg_id, payload ≤ 64 KiB)
        ▼
   ┌───────────── PostgreSQL transaction ─────────────┐
   │ существующий client_msg_id? → вернуть его        │
   │ membership check                                │
   │ UPDATE chats SET last_seq=last_seq+1 RETURNING  │
   │ INSERT messages                                 │
   │ для каждого устройства-получателя:              │
   │   UPDATE devices SET last_seq=last_seq+1        │
   │   INSERT device_outbox(seq, event_id, payload)  │
   └─────────────────────────────────────────────────┘
        ▼
   dispatcher: Claim (FOR UPDATE SKIP LOCKED) → hub.Send → MarkDelivered
        │                                   ↘ ErrOffline → backoff
        ▼
   WebSocket: {"type":"event","event":{seq,event_id,...}}
        ▼
   client ack(seq) → acked_at, devices.last_acked_seq
        ▼
   reconnect: GET /poc/v1/sync?since_seq=N или WS ?since_seq=N
```

### 2.1. Инварианты

| # | Инвариант | Механизм |
|---|---|---|
| I1 | Сообщение и outbox-события атомарны | одна транзакция |
| I2 | Дубликат `client_msg_id` не создаёт второе сообщение | `UNIQUE (sender_device_id, client_msg_id)` + fast-path + обработка 23505 |
| I3 | События на устройство строго упорядочены по `seq` | `min(seq)` на устройство + SKIP LOCKED + проверка `lastSeq` в hub |
| I4 | Устройства независимы | свой `seq`, свой `last_acked_seq`, свой курсор |
| I5 | Offline не теряет данные | строки остаются в outbox, `Sync` отдаёт `acked_at IS NULL` |
| I6 | Повторная доставка безопасна | `event_id` + клиентская дедупликация; ack идемпотентен |
| I7 | Падение после commit не теряет | outbox переживает рестарт, dispatcher подхватывает |
| I8 | Разрыв последовательности обнаружим | клиент сравнивает `expected_seq`; сервер отдаёт `409 sync_gap` при курсоре впереди head |

---

## 3. Реализация

### 3.1. Файлы

| Файл | Роль |
|---|---|
| `internal/poc/delivery/engine.go` | `Send` (транзакция, идемпотентность), `Sync`, `Ack`, `DetectGap` |
| `internal/poc/delivery/store.go` | SQL: membership, seq, outbox, claim, retry, ack |
| `internal/poc/delivery/dispatcher.go` | claim-цикл, backoff, статистика |
| `internal/poc/delivery/hub.go` | WebSocket-хаб, порядок, дедупликация по `lastSeq` |
| `internal/poc/delivery/api.go` | HTTP/WS, auth-middleware, problem+json |
| `internal/poc/delivery/token.go` | HMAC-токен (POC-замена сессиям) |
| `internal/poc/delivery/ulid.go` | ULID (формат из `DATABASE.md`) |
| `cmd/poc-delivery/main.go` | бинарник POC |
| `cmd/poc-load/main.go` | нагрузочный harness |

### 3.2. Транзакция отправки

```go
tx := pool.Begin()
// 1. replay?
if existing, ok := store.ExistingMessage(tx, deviceID, clientMsgID); ok { return existing }
// 2. права
store.Membership(tx, chatID, userID)
// 3. порядок в чате (ADR-0004, вариант 1)
chatSeq := store.BumpChatSeq(tx, chatID)      // UPDATE chats ... RETURNING last_seq
// 4. сообщение
msg := store.InsertMessage(tx, ...)
// 5. fan-out по устройствам
for _, dev := range store.MemberDeviceIDs(tx, chatID, senderDeviceID) {
    seq := store.BumpDeviceSeq(tx, dev)        // UPDATE devices ... RETURNING last_seq
    store.InsertOutbox(tx, dev, seq, NewULID(), "message.new", chatID, msgJSON)
}
tx.Commit()
```

Конкурентный дубликат обрабатывается ошибкой `23505` → rollback → чтение победителя → `200 OK` с `duplicate:true`.

### 3.3. Claim и порядок

Первая версия использовала коррелированный `min(seq)` по всем недоставленным строкам. Это дало две проблемы:

1. **O(n²):** `min(seq)` проходил по истории доставленных, но не подтверждённых строк; при 2 500 событиях пропускная способность падала до ~6 msg/s.
2. **Нарушение порядка:** строка с истёкшим backoff исключалась из `min`, и следующие seq обгоняли её; `hub.Send` отбрасывал опоздавшее событие как «уже доставленное» → потеря в live-канале.

Итоговая формула:

```sql
WITH head AS (            -- голова очереди на устройство, БЕЗ фильтра backoff
    SELECT device_id, min(seq) AS seq
    FROM device_outbox
    WHERE delivered_at IS NULL AND acked_at IS NULL
    GROUP BY device_id
),
picked AS (
    SELECT o.device_id, o.seq
    FROM device_outbox o
    JOIN head h ON h.device_id = o.device_id AND h.seq = o.seq
    WHERE o.next_attempt_at <= now()          -- backoff применяется к голове
      AND (o.claimed_at IS NULL OR o.claimed_at < now() - make_interval(secs => $3))
    ORDER BY o.seq LIMIT $1
    FOR UPDATE OF o SKIP LOCKED
)
UPDATE device_outbox d SET claimed_at = now(), claimed_by = $2
FROM picked p WHERE d.device_id = p.device_id AND d.seq = p.seq
RETURNING ...;
```

Плюс partial index:

```sql
CREATE INDEX device_outbox_claimable_idx
    ON device_outbox (device_id, seq)
    WHERE delivered_at IS NULL AND acked_at IS NULL;
```

**Свойство:** backoff головы блокирует последующие события **этого устройства** (ordering > latency), но не блокирует другие устройства.

### 3.4. Backoff

`100ms · 2^attempts`, потолок 30 c, максимум 10 попыток; после — строка «паркуется» на час, но остаётся доступной через `Sync` (не теряется).

### 3.5. ACK

```sql
UPDATE device_outbox SET acked_at=now(), delivered_at=coalesce(delivered_at,now())
WHERE device_id=$1 AND seq <= $2 AND acked_at IS NULL;
UPDATE devices SET last_acked_seq=GREATEST(last_acked_seq,$2) WHERE id=$1;
```

Идемпотентен; ack подразумевает delivered.

---

## 4. Найденные дефекты (и исправления)

| # | Дефект | Влияние | Исправление |
|---|---|---|---|
| D1 | В схеме Stage 1 не было `devices.last_seq` | невозможно выделить seq в транзакции | миграция `0003` |
| D2 | `min(seq)` по истории → O(n²) | 6 msg/s при 500 сообщениях | partial index + grouped CTE (`0004`) |
| D3 | Backoff головы исключал её из `min` → обгон и потеря live-события | дыры в потоке, ложные «доставлено» | `head` без фильтра backoff |
| D4 | Тесты делили БД с запущенным load-сервером | «фантомные» attempts, невоспроизводимость | тесты — только на выделенной БД; сервер остановлен |
| D5 | `chat_seq` через `UPDATE chats` — hotspot | p50 отправки растёт с fan-out (19 ms → 110 ms при 10 устройствах) | зафиксировано в ADR-0004, вариант 1 оставлен для MVP |

D4 — важный процессный вывод: **integration-тесты обязаны иметь эксклюзивную БД**; иначе внешний dispatcher конкурирует за `SKIP LOCKED` и искажает картину.

---

## 5. Тесты

Запуск:

```powershell
$env:NEXUS_TEST_DATABASE_URL="postgres://postgres@127.0.0.1:55432/nexus_poc?sslmode=disable"
go test ./internal/poc/delivery -count=1 -v
```

| Тест | Что доказывает |
|---|---|
| `TestNormalDeliveryAndAck` | доставка, seq, ack, `delivered_at/acked_at` |
| `TestIdempotentReplayDoesNotDuplicate` | 201→200, один `messages`, один outbox |
| `TestConcurrentSameClientMsgID` | 8 параллельных одинаковых запросов → одно сообщение |
| `TestOfflineDeviceRecoversViaSync` | offline → 3 события → reconnect `since=0` → 1,2,3 |
| `TestDispatcherRestartRedeliversPending` | остановка dispatcher → pending → новый dispatcher доставляет |
| `TestMessageSurvivesProcessCrashAfterCommit` | новый pool после «краха» видит сообщение и событие |
| `TestMultipleDevicesGetIndependentSequences` | A2 и B1 получают 1..2 независимо; отправитель — 0 |
| `TestConcurrentSendsKeepPerDeviceOrder` | 40 параллельных → `chat_seq` 1..40 без дыр, доставка строго 1..40 |
| `TestGapIsDetectableAndSyncRejectsFutureCursor` | удалённая строка → разрыв; курсор впереди → 409 |
| `TestAcknowledgementIsIdempotent` | повторный ack безопасен |
| `TestBackoffDoesNotSkipHeadOfLine` | offline-голова не пропускается, порядок 1..5 |
| `TestMLSCiphertextIsOpaqueTransport` | реальный MLS-шифротекст проходит без изменений |
| unit: ULID, token, gap, backoff, normalize | формат/подпись/границы |

**Результат:** 24 PASS / 0 FAIL (`docs/stage2/measurements/go-tests.log`).

---

## 6. Нагрузочные измерения

Стенд: Windows, локальный PostgreSQL 17.7, один процесс `poc-delivery` (dispatcher tick 5 ms, 2 worker, pool 50), клиент — тот же хост (loopback). Это **не** продакшн-бенчмарк: цифры показывают порядок и узкие места, а не потолок.

| Сценарий | msg/s | send p50/p95 | delivery p50/p95/p99 | acks | потери |
|---|---|---|---|---|---|
| 1 000 msg → 1 устройство, 16 отправителей | 199 | 19 / 73 ms | 1 681 / 3 185 / 3 330 ms | 1 000 | 0 |
| 500 msg → 5 устройств, 16 отправителей | 190 | 42 / 180 ms | 291 / 562 / 789 ms | 2 500 | 0 |
| 2 000 msg → 10 устройств, 32 отправителя | 72 | 110 / 2 061 ms | 120 / 2 069 / 5 427 ms | 20 000 | 0 |

Сырые данные: `docs/stage2/measurements/load-*.json`.

### Интерпретация

1. **Fan-out — главный множитель стоимости.** Один `Send` при 10 устройствах делает 1 chat-update, 10 device-update и 10 outbox-insert в одной транзакции; при 32 конкурентных отправителях `UPDATE chats` сериализует запись. Отсюда p95 2 s у send и общий потолок 72 msg/s (720 событий/s).
2. **Один канал на устройство даёт ~200 событий/s.** При 1 устройстве dispatcher упирается в один claim на тик; при 5 устройствах — 5 событий на claim, поэтому суммарная пропускная способность выше.
3. **Задержка доставки на 1 устройстве (1,7 s p50) — это очередь, а не сеть:** 1 000 сообщений отправлены за 1,68 s, dispatcher обрабатывает ~200/s, поэтому хвост ждёт.
4. Все сценарии: `missing_deliveries=0`, `send_errors=0`.

### Что это значит для Stage 2

- Для MVP (личные чаты, 1–5 устройств, десятки msg/s) текущей схемы достаточно.
- Перед группами на 500+ участников нужен **lane-worker на устройство** (непрерывный цикл, а не тик) и/или батчирование fan-out; `UPDATE chats` — кандидат на замену (ADR-0004).
- ACK на каждое событие создаёт транзакцию на сообщение; нужен батч-ack (раз в 100–200 ms или по N событий).

---

## 7. Ограничения и нерешённые проблемы

| # | Ограничение | Следствие |
|---|---|---|
| L1 | Hub в памяти одного процесса | несколько инстансов не видят соединения друг друга; нужен Redis/NATS |
| L2 | Claim — один `seq` на устройство за вызов | потолок ~200 событий/s на канал |
| L3 | Нет GC `device_outbox` | таблица растёт; нужна политика retention + snapshot |
| L4 | Нет снапшотов | после истечения retention клиент не догонит без полной перезагрузки |
| L5 | `Sync` без пагинации по `has_more` (POC-упрощение) | максимум 500 событий за раз |
| L6 | ACK на каждое событие | лишние транзакции |
| L7 | HMAC-токен вместо сессий/refresh | не production-auth |
| L8 | `chat_seq` hotspot | p95 растёт с fan-out |
| L9 | Нет метрик Prometheus (только логи) | нужны счётчики claim/deliver/retry/backlog |
| L10 | Тесты требуют внешней БД | нужен testcontainers/CI-service |

---

## 8. Вывод

POC A **достиг цели**: гарантии I1–I8 подтверждены тестами, включая падение после коммита, offline-догон, мультиустройство и параллельную отправку. Нагрузка выявила реальные узкие места (fan-out, один канал, ACK-на-событие) и дала числа для планирования Stage 2.

**Рекомендация:** перенести `internal/poc/delivery` в `internal/delivery` с исправлениями L1–L6 до начала групп; ADR-0004 оставить вариантом 1 с порогом пересмотра.
