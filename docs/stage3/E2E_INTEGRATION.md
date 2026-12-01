# End-to-End Integration (Stage 3, Task 9)

**Тест:** `internal/poc/delivery/e2e_test.go` — `TestE2E_Go_Postgres_WS_MLS`
**Статус:** проходит (Go 1.25, PostgreSQL 17.7, Rust CLI, Windows host)

---

## 1. Что объединено

```
Go HTTP API ── PostgreSQL (messages + device_outbox) ── WebSocket
      │                                                     │
      └────────────── MLS ciphertext (opaque) ──────────────┘
                                                     Rust nexus-crypto
                                                     (persistent state file)
```

Rust вызывается как отдельный процесс `nexus-crypto-cli` на **каждую**
операцию: create/open, keypackage, create-group, add-member, join, encrypt,
process, remove-member, members, epoch. Это одновременно проверяет
персистентность: если состояние не записалось, следующий процесс не сможет
продолжить.

## 2. Сценарий (по требованиям Task 9)

| # | Шаг | Реализация |
|---|---|---|
| 1 | A1 регистрирует устройство | `NewDevice` (серверная модель устройства) |
| 2 | B1 регистрирует устройство | `NewDevice` |
| 3 | Создаётся защищённый диалог | `CreateDirectChat` + MLS `create-group` |
| 4 | A1 отправляет сообщение | CLI `encrypt` → hex |
| 5 | Go принимает ciphertext | `POST /poc/v1/chats/{id}/messages` type `mls_application` |
| 6 | PostgreSQL сохраняет ciphertext | `messages.payload` (JSONB) |
| 7 | WS доставляет B1 | dispatcher → hub |
| 8 | B1 сохраняет MLS-состояние | CLI `process` (persist before Ok) |
| 9 | B1 подтверждает обработку | ACK (WS frame + engine ack) |
| 10 | B1 расшифровывает | CLI `process` → plaintext |
| 11 | Перезапуск A1/B1 | новый сервер (новый Hub/API) + CLI-процессы |
| 12 | Переписка продолжается | второе сообщение после рестарта |
| 13 | Добавляется A2 | CLI `add-member` → Commit + Welcome |
| 14 | A2 безопасно присоединяется | Commit → B1, Welcome → A2 |
| 15 | B1 отзывается | CLI `remove-member` по leaf index |
| 16 | Отозванное устройство не получает секреты | `process` возвращает ошибку |

## 3. Проверки конфиденциальности

После сценария тест проверяет:

- ни одна строка `messages.payload` не содержит plaintext-маркеры;
- серверный лог (перехвачен в `bytes.Buffer`) не содержит маркеров;
- в сохранённом payload нет `private`/`welcome_hex`;
- Go не вызывает MLS: единственное, что он делает с ciphertext — хранит и
  пересылает.

## 4. Найденные проблемы (реальные)

1. **Курсор реконнекта нельзя хранить в переменной.** После ACK по WS тест
   переподключался со старым `lastSeq` и получал уже обработанное сообщение.
   Исправление: курсор читается из `devices.last_acked_seq` (durable).
2. **Новое устройство получает Commit, которым его добавили.** Сервер
   fan-out'ит Commit всем устройствам-членам, включая только что добавленное.
   Клиент обязан игнорировать устаревший Commit (эпоха ≤ текущей), а не
   падать. В тесте это явно обрабатывается.
3. **ACK по WS асинхронен.** Для детерминированного E2E курсор фиксируется
   через engine (`engine.Ack`) после обработки; WS-ACK проверяется отдельными
   тестами delivery. Это осознанный компромисс теста, не продуктовая логика.
4. **MLS-ошибка маппится в `Decrypt`.** Сообщение «stale epoch, replay or
   wrong group» не различает причины; для UX нужен более точный маппинг.

## 5. Как запустить

```powershell
$env:NEXUS_DATABASE_URL="postgres://postgres@127.0.0.1:55432/nexus_poc?sslmode=disable"
$env:NEXUS_TEST_DATABASE_URL=$env:NEXUS_DATABASE_URL
$env:NEXUS_CRYPTO_CLI="C:\...\nexusgram\target\debug\nexus-crypto-cli.exe"
cargo build -p nexus-crypto --bin nexus-crypto-cli
go test ./internal/poc/delivery -run TestE2E -v
```

Без `NEXUS_CRYPTO_CLI` тест **пропускается** с явным сообщением. В CI CLI
собирается шагом `rust build CLI`, и `NEXUS_CRYPTO_CLI` указывает на
`target/debug/nexus-crypto-cli`, поэтому тест выполняется на каждом прогоне.

Linux/macOS — то же самое:

```bash
cargo build -p nexus-crypto --bin nexus-crypto-cli
export NEXUS_CRYPTO_CLI="$PWD/target/debug/nexus-crypto-cli"
export NEXUS_TEST_DATABASE_URL="postgres://nexus:nexus@localhost:5432/nexus_test?sslmode=disable"
go test ./internal/poc/delivery -run TestE2E -v
```

## 6. Ограничения

- Один серверный процесс и один PostgreSQL; нет multi-node.
- Нет реальных мобильных клиентов — CLI эмулирует их поведение.
- Нет push-уведомлений и фоновой доставки.
- Тест не проверяет производительность (для этого Stage 2 load).
- Windows-хост: пути и атомарная замена файлов проверены на Windows; тот же
  тест проходит на Linux (локально и в CI).
