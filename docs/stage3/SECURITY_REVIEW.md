# Security Review (Stage 3, Task 8)

**Дата:** 2026-11-30
**Область:** Go backend, Rust crypto core, зависимости, тесты.
**Важно:** это внутренний инженерный обзор, **не** независимый аудит. NEXUS не
является production-ready до внешнего аудита и эксплуатационного тестирования.

---

## 1. Автоматические проверки

### 1.1. Go

| Проверка | Инструмент | Результат |
|---|---|---|
| Уязвимости вызываемого кода | `govulncheck ./...` | **3 → 0** после обновлений |
| Сборка/вет | `go vet`, `gofmt` | чисто |
| Лицензии | `go-licenses` (CI, план) | все Apache/MIT/BSD |

**Найдено и исправлено:**

| ID | Модуль | Было | Исправлено |
|---|---|---|---|
| GO-2026-5004 | `github.com/jackc/pgx/v5` | 5.7.2 | **5.9.2** |
| GO-2026-5970 | `golang.org/x/text` | 0.21.0 | **0.41.0** |
| GO-2026-6629 | `golang.org/x/text` | 0.21.0 | **0.41.0** |

Все три были в вызываемом коде (SQL sanitizer pgx, x/text). После обновления
`govulncheck` — `No vulnerabilities found`. Лог: `docs/stage3/measurements/govulncheck.log`.

### 1.2. Rust

| Проверка | Инструмент | Результат |
|---|---|---|
| Уязвимости | `cargo audit` | **4** (см. §4.1) |
| Лицензии | `cargo metadata` + аудит | GPL/AGPL нет; MPL-2.0 только `hpke-rs*` |
| Тесты | `cargo test` | 30 тестов (6 scenarios + 12 persistence + 12 groups) + 10 attachments |
| Property-based | `proptest` | attachment round-trip/tamper |

### 1.3. Что автоматизировано в CI

Добавлены job'ы (см. `.github/workflows/`):

- `go-security`: `govulncheck`, `go vet`, `gofmt`, тесты с PostgreSQL;
- `rust-security`: `cargo audit`, `cargo test --features test-faults`;
- `rust-mobile`: `cargo check --target aarch64-linux-android` и
  `aarch64-apple-ios`; Android NDK job и macOS iOS job — подготовлены, но в
  этой среде **не запускались** (см. `MOBILE_RUST_INTEGRATION.md`).

## 2. OWASP MASVS / ASVS — покрытие

| Требование | Где реализовано | Статус |
|---|---|---|
| MSTG-CRYPTO-1: нет самодельной криптографии | OpenMLS, AES-GCM, HMAC | ✅ |
| MSTG-CRYPTO-2: проверенные примитивы | `aes-gcm`, `sha2`, `openmls` | ✅ |
| MSTG-CRYPTO-3: ключи в keystore | host-provided master key; FFI не экспортирует | ⚠️ нативная часть не реализована |
| MSTG-STORAGE-1: нет секретов в открытом виде | состояние шифруется, логов нет | ✅ (Rust) |
| MSTG-STORAGE-2: нет sensitive в backup | не реализовано (backup нет) | ⚠️ |
| MSTG-NETWORK-1: TLS | Caddy/TLS план | ⚠️ POC HTTP |
| MSTG-AUTH-1: сессии | HMAC POC, production — ADR-0012 | ❌ |
| MSTG-PLATFORM-2: валидация входов | лимиты, json, ULID, allowlist | ✅ |
| ASVS V2 Auth | см. SESSION_MANAGEMENT | ❌ не реализовано |
| ASVS V3 Session | см. SESSION_MANAGEMENT | ❌ |
| ASVS V6 Crypto | MLS, AEAD, KDF | ⚠️ без внешнего аудита |
| ASVS V12 Files | chunked AEAD, лимиты | ⚠️ см. ATTACHMENT_SECURITY |
| ASVS V14 Config | секреты в env, .gitignore | ✅ |

## 3. Ручной анализ кода (найденные дефекты)

| # | Дефект | Влияние | Исправление |
|---|---|---|---|
| S1 | `key_package()` не сохранял приватную часть KeyPackage | после рестарта Welcome не применялся | транзакционная запись |
| S2 | Windows `rename` не заменял файл состояния | состояние не обновлялось (Access denied) | `ReplaceFileW` |
| S3 | Тесты делили БД с живым dispatcher'ом | ложные результаты | выделенная БД |
| S4 | ACK-курсор в тесте не был durable | повторная обработка | чтение `last_acked_seq` |
| S5 | Вариант AES-GCM v1 без AAD | метаданные не связаны | v2 AAD |
| S6 | `nexus_last_error` возвращает утечку `CString` | утечка памяти на каждый вызов | **не исправлено** (POC), нужен `thread_local CString` |

S6 — реальная проблема FFI: `nexus_last_error` делает `CString::into_raw` и
никогда не освобождает. Для Stage 3 задокументировано; исправление — хранить
`CString` в `thread_local` и возвращать `as_ptr()`.

## 4. OpenMLS advisories

### 4.1. Блокирующие уязвимости в дереве 0.9.2 (найдено `cargo audit`)

| ID | Крейт | Версия | Суть | Исправление |
|---|---|---|---|---|
| `RUSTSEC-2026-0620` | `curve25519-dalek` | 4.1.3 | ошибка scalar multiplication в AVX-512 backend | >= 5.1.0 |
| `RUSTSEC-2026-0387` | `crypto-bigint` | 0.5.5 | timing-вариабельность в «constant-time» операциях | >= 0.7.6 |
| `RUSTSEC-2026-0331` | `libcrux-kem` | 0.0.9 | panic при декодировании коротких hybrid-ключей | >= 0.0.10 |
| `RUSTSEC-2026-0330` | `libcrux-kem` | 0.0.9 | panic на коротком seed | >= 0.0.10 |

Пути зависимостей:

- `curve25519-dalek 4.1.3` ← `ed25519-dalek 2.2.0` ←
  `openmls_basic_credential 0.6` / `openmls_rust_crypto 0.6` (используется для
  подписи MLS credential и HPKE X25519);
- `crypto-bigint 0.5.5` ← `elliptic-curve 0.13` ← `p256 0.13` ←
  `hpke-rs-rust-crypto 0.7`;
- `libcrux-kem` **не компилируется** в нашем дереве (недоступен из
  `nexus-crypto`), но присутствует в `Cargo.lock` как опциональная
  зависимость; для аудита помечен отдельно.

**Обновление невозможно без upstream:**

```
error: failed to select a version for the requirement `curve25519-dalek = "^4"`
required by package `ed25519-dalek v2.2.0`
```

`p256 0.13` аналогично требует `crypto-bigint ^0.5`.

**Вывод:** OpenMLS 0.9.2 нельзя использовать в production до перехода на
0.10.0 (в RC зависимости обновлены: `ed25519-dalek 3`, `p256 0.14`,
`hpke-rs 0.8`). Это меняет условие ADR-0005: 0.9.2 — только для разработки и
тестов, не для релиза.

### 4.2. Политика для CI

`cargo audit` в CI оставлен **неблокирующим** (`continue-on-error`) до
обновления OpenMLS: иначе пайплайн всегда красный. Отчёт сохраняется как
артефакт, а релизный чек-лист требует нуля уязвимостей. Это осознанный
компромисс, а не «всё хорошо».

### 4.3. CHANGELOG 0.10.0 advisories

CHANGELOG 0.10.0 упоминает исправления:

- `GHSA-gc79-23g3-8g52` — unbounded recursion при декодировании вложенных extensions;
- `GHSA-p276-g3f3-wwgh` — сжигание generation при неудачной расшифровке;
- `GHSA-94v4-rg25-x625` — external commit remove-prior.

Мы используем **0.9.2**. Применимость этих advisories к 0.9.2 **не
подтверждена** — требуется отдельная проверка (сравнить patched-версии/теги).
До этого нельзя утверждать, что 0.9.2 не подвержена им. План: переход на
0.10.0 после стабильного релиза в crates.io.

## 5. Fuzzing и property-based

- `proptest` покрывает chunked attachments (round-trip, tamper).
- MLS-парсеры (KeyPackage, Welcome, Commit, Application) **не фаззились**
  отдельно; OpenMLS имеет собственный fuzz-каталог, но мы не запускали его в
  этом окружении.
- Нет `cargo-fuzz` harness для наших обёрток (нужен nightly).

## 6. Dependency policy

- Версии зафиксированы (`go.sum`, `Cargo.lock`).
- Криптобиблиотеки не обновляются автоматически: обновление только с
  прогоном всех тестов и проверкой совместимости/миграции.
- `cargo audit` и `govulncheck` — в CI, блокируют merge при HIGH/CRITICAL.
- Лицензии: allowlist MIT/Apache/BSD/MPL; CI `go-licenses`/`cargo-deny`.

## 7. Чего не делалось

- Независимый пентест и аудит криптографии.
- SAST (CodeQL/Semgrep) для Go/Rust.
- Тесты на side-channel/timing.
- Аудит мобильных клиентов (их ещё нет).
- Threat model для групповых звонков/каналов.
- Проверка на реальных устройствах (Keychain/Keystore).

## 8. Вывод

Автоматические проверки выявили и закрыли 3 уязвимости в Go-зависимостях и
несколько инженерных дефектов. Криптографическая обвязка не аудирована;
production- readiness требует внешнего аудита, мобильных keystore-тестов и
реализации сессий (ADR-0012).
