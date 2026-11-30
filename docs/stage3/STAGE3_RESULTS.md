# Stage 3 — Production Foundation & Security Hardening: Results

**Дата:** 2026-11-30
**База:** `e6bb528` (Stage 2) → Stage 3
**Документы:** [MLS_PERSISTENCE](MLS_PERSISTENCE.md), [MLS_GROUP_TESTING](MLS_GROUP_TESTING.md), [ATTACHMENT_SECURITY](ATTACHMENT_SECURITY.md), [OUTBOX_MAINTENANCE](OUTBOX_MAINTENANCE.md), [E2E_INTEGRATION](E2E_INTEGRATION.md), [SECURITY_REVIEW](SECURITY_REVIEW.md), [IDENTITY_AND_DEVICE_TRUST](IDENTITY_AND_DEVICE_TRUST.md), [KEY_TRANSPARENCY](KEY_TRANSPARENCY.md), [SESSION_MANAGEMENT](SESSION_MANAGEMENT.md), [MOBILE_RUST_INTEGRATION](MOBILE_RUST_INTEGRATION.md)

---

## 1. Вердикт по задачам

| Задача | Статус | Комментарий |
|---|---|---|
| 1. Persistent MLS storage | ✅ реализовано | AES-256-GCM, атомарная замена, транзакции, 12 тестов |
| 2. Identity & device trust | 📐 дизайн (ADR-0011) | сертификаты/account key не реализованы |
| 3. Multi-member MLS testing | ✅ 12 тестов | 19 из 20 сценариев; resync не реализован |
| 4. Mobile Rust integration | ⚠️ частично | check для Android/iOS — да; линковка/смоук — **нет** (нет NDK/Xcode) |
| 5. Session management | 📐 дизайн (ADR-0012) | HMAC-прототип остаётся; блокеры зафиксированы |
| 6. Outbox maintenance | ✅ реализовано | GC только acked, backlog/stuck отчёты, метрики, 6 тестов |
| 7. Attachment hardening | ✅ v2 | chunked AEAD, AAD, 10 тестов + proptest |
| 8. Security testing | ⚠️ частично | govulncheck (3→0), cargo audit (4 открытых), proptest; fuzz/SAST нет |
| 9. E2E integration | ✅ проходит | Go+PG+WS+MLS+persistent state, 16 шагов |

**NEXUS не является production-ready.** Ниже — почему.

## 2. Что реально запускалось

| Проверка | Команда | Результат |
|---|---|---|
| Go тесты (включая E2E) | `go test ./... -count=1 -v` | **31 PASS / 0 FAIL** |
| Rust тесты | `cargo test -p nexus-crypto --features test-faults --all-targets` | **40 PASS / 0 FAIL** (6 scenarios + 12 persistence + 12 groups + 10 attachments) |
| Go уязвимости | `govulncheck ./...` | 3 найдено → обновлены → **0** |
| Rust уязвимости | `cargo audit` | **4** (см. §5) |
| Windows release | `cargo build --release -p nexus-crypto` | `.dll` 3.1 MB + `.lib` |
| Android check | `cargo check --target aarch64-linux-android` | ✅ |
| iOS check | `cargo check --target aarch64-apple-ios` | ✅ |
| Android link | `cargo build --target aarch64-linux-android` | ❌ `linker cc not found` (нет NDK) |
| iOS link | `cargo build --target aarch64-apple-ios` | ❌ `linker cc not found` (нужен macOS/Xcode) |

Логи: `docs/stage3/measurements/`.

## 3. Что реализовано

### 3.1. Крипто-ядро

- `storage.rs`: зашифрованное состояние (AES-256-GCM), формат `NXMS v1`,
  атомарная замена (`rename`/`ReplaceFileW`), lock-файл, `rekey`.
- `Client::create/open/rekey`; транзакции на каждую мутирующую операцию;
  rollback состояния и перезагрузка группы при ошибке записи.
- `key_package()` теперь сохраняет приватную часть KeyPackage (найденный баг).
- Chunked attachments v2: nonce prefix+counter, AAD (file_id/version/final/
  total/index), sha256, лимит 2 GiB.
- FFI: `nexus_client_create/open/rekey`, `nexus_epoch`, `nexus_members_json`,
  `include/nexus_crypto.h`.
- CLI `nexus-crypto-cli` (create/keypackage/create-group/add-member/remove-member/
  join/members/epoch/encrypt/process) — используется E2E.

### 3.2. Backend

- `maintenance.go` + `outbox_stats.go`: GC только `acked_at IS NOT NULL` и
  старше 7 дней; батчи; backlog/stuck-head отчёты; диагностика устройства.
- `api_admin.go`: `/poc/v1/dev/metrics` (Prometheus text),
  `/poc/v1/dev/outbox/{id}`, `/poc/v1/dev/maintenance/run`.
- Миграция `0005_outbox_acked_index`.
- Обновлены `pgx` 5.7.2 → 5.9.2, `x/text` 0.21 → 0.41 (3 CVE).

### 3.3. Документация

10 документов Stage 3 + 5 ADR (0010–0014); ADR-0005 обновлён: 0.9.2
**заблокирована** для production.

## 4. Найденные дефекты (исправлены)

| # | Дефект | Как найден | Исправление |
|---|---|---|---|
| D1 | `key_package()` не сохранял приватную часть | CLI E2E: `NoMatchingKeyPackage` после рестарта | транзакционная запись |
| D2 | Windows `rename` не заменяет файл | persistence tests: `Access denied` | `ReplaceFileW` |
| D3 | TempDir в `%TEMP%` недоступен в sandbox | тесты падали | `CARGO_TARGET_TMPDIR` |
| D4 | ACK-курсор в переменной, не durable | E2E: повторная обработка | чтение `last_acked_seq` |
| D5 | Новое устройство получает свой add-Commit | E2E: stale epoch | клиент игнорирует устаревший Commit |
| D6 | Тесты делили БД с живым dispatcher | Stage 2/3 | выделенная БД |
| D7 | `nexus_last_error` течёт память | code review | **не исправлено**, задокументировано |

## 5. Уязвимости

### 5.1. Go (исправлено)

| ID | Модуль | Было → стало |
|---|---|---|
| GO-2026-5004 | pgx | 5.7.2 → 5.9.2 |
| GO-2026-5970 | x/text | 0.21.0 → 0.41.0 |
| GO-2026-6629 | x/text | 0.21.0 → 0.41.0 |

`govulncheck` после обновления: «No vulnerabilities found».

### 5.2. Rust (НЕ исправлено — блокер)

| ID | Крейт | Версия | Исправление |
|---|---|---|---|
| RUSTSEC-2026-0620 | curve25519-dalek | 4.1.3 | >= 5.1.0 |
| RUSTSEC-2026-0387 | crypto-bigint | 0.5.5 | >= 0.7.6 |
| RUSTSEC-2026-0331 | libcrux-kem | 0.0.9 | >= 0.0.10 |
| RUSTSEC-2026-0330 | libcrux-kem | 0.0.9 | >= 0.0.10 |

`curve25519-dalek` и `crypto-bigint` **компилируются** в нашем дереве (через
`ed25519-dalek 2.2` и `p256 0.13`); обновление невозможно без upstream.
`libcrux-kem` в сборку не входит, но присутствует в lock-файле.

**Следствие:** крипто-ядро на OpenMLS 0.9.2 нельзя выпускать в production.
Нужен переход на 0.10.0 (в RC зависимости уже обновлены) — см. ADR-0005.

## 6. Мобильные сборки — честно

| Платформа | Компиляция | Линковка | Smoke |
|---|---|---|---|
| Windows x64 | ✅ | ✅ | ✅ (Rust tests) |
| Android arm64 | ✅ check | ❌ нет NDK | ❌ |
| iOS arm64 | ✅ check | ❌ нет macOS/Xcode | ❌ |

CI-workflow `mobile.yml` подготовлен (Android NDK, macOS XCFramework), но в
этом окружении **не запускался**. Платформы не объявляются поддерживаемыми.

## 7. Что осталось незакрытым (риски production)

| # | Риск | Уровень |
|---|---|---|
| R1 | RUSTSEC-2026-0620/0387 в crypto-зависимостях | **критический** |
| R2 | Нет production-сессий (HMAC POC) | высокий |
| R3 | Сервер может подменить устройство (нет сертификатов) | высокий |
| R4 | Нет key transparency | средний |
| R5 | Нет линковки/смоука на iOS/Android | высокий |
| R6 | Нет внешнего аудита криптографии | высокий |
| R7 | Нет `catch_unwind`, FFI-ошибки текут | средний |
| R8 | Resync/форки MLS не реализованы | средний |
| R9 | Один узел, in-memory Hub, нет snapshot outbox | средний |
| R10 | Нет fuzz/SAST, нет тестов на реальных устройствах | средний |

## 8. Изменения ADR

| ADR | Изменение |
|---|---|
| ADR-0005 | статус: accepted, **заблокировано** для production (0.9.2 advisories) |
| ADR-0010 | новое: encrypted persistent MLS storage |
| ADR-0011 | новое: account signing key + device certificates (proposed) |
| ADR-0012 | новое: opaque access/refresh sessions (proposed) |
| ADR-0013 | новое: C ABI как единый FFI, UniFFI позже |
| ADR-0014 | новое: chunked attachment AEAD v2 (с ограничениями) |

## 9. Что должно войти в Stage 4

1. **Обновление OpenMLS 0.10** (или патч зависимостей) — блокер релиза.
2. Реализация auth + sessions (ADR-0012), rate limit, WS ticket.
3. Device certificates/account key (ADR-0011) + UI подтверждения.
4. Мобильная линковка: NDK/Xcode CI, JNI/Swift-обёртки, smoke на устройствах.
5. Keychain/Keystore для master key + тест «перезагрузка устройства».
6. Resync/external commit и сериализация Commit'ов на сервере.
7. Snapshot outbox + Prometheus-метрики/Alerts.
8. Fuzz MLS-парсеров, `catch_unwind`, исправление `nexus_last_error`.
9. Внешний аудит криптографии и пентест.

## 10. Заключение

Stage 3 закрыл три самых опасных ограничения Stage 2: состояние MLS теперь
переживает перезапуск и сбой записи, многопользовательские группы проверены,
E2E-путь Go→PostgreSQL→WebSocket→MLS→Rust работает. Найдены и исправлены
реальные дефекты, закрыты 3 Go-уязвимости.

При этом **безопасность не подтверждена**: остаются известные уязвимости в
Rust-зависимостях, нет production-сессий, device trust и key transparency,
нет мобильной линковки и независимого аудита. NEXUS не следует называть
production-ready до закрытия R1–R6.
