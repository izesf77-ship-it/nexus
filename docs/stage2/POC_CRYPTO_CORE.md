# POC B — NEXUS Crypto Core (OpenMLS)

**Дата:** 2026-11-30
**Статус:** завершён; крипто-сценарии и мобильная компиляция проверены, кросс-линковка заблокирована отсутствием SDK/NDK на хосте
**Код:** `crates/nexus-crypto/`
**Связанные документы:** `SECURITY.md`, `THREAT_MODEL.md`, `docs/stage2/INTEGRATION.md`, ADR-0005

---

## 1. Проверка версии OpenMLS

| Источник | Версия | Комментарий |
|---|---|---|
| Клон Stage 0 (`_research/repos/openmls`) | `0.10.0-rc.1` | workspace `Cargo.toml`, коммит `b792393` (2026-11-23) |
| crates.io, `max_version` | **`0.10.0-rc.1`** | стабильной `0.10.0` в реестре **нет** |
| crates.io, последняя стабильная | **`0.9.2`** | выбрана для POC |
| `CHANGELOG.md` | раздел `0.10.0 (2026-11-23)` | изменения описаны, но релиз не опубликован в crates.io на 2026-11-30 |

**Вывод:** «релиз 0.10.0» существует только как RC + changelog. Для POC и для продукта используем **0.9.2**; RC не берём (правило «не использовать экспериментальные функции без обоснования»).

### 1.1. Что меняется в 0.10 (по CHANGELOG)

- **Breaking:** async-режим StorageProvider (feature `async`), `ExportedSecret<T>` вместо `Vec<u8>` в export-функциях, `Capabilities` без дефолтов, MSRV 1.94.
- Добавлены: subgroup branching, reinit, external PSK, `CommitBuilder::with_aad`, lifetime policy, `validate_key_package_for_add`.
- **Исправления безопасности** (указаны в 0.10.0): `GHSA-gc79-23g3-8g52` (unbounded recursion при декодировании вложенных extensions), `GHSA-p276-g3f3-wwgh` (сжигание generation при неудачной расшифровке), `GHSA-94v4-rg25-x625` (external commit remove-prior).
- PQ ciphersuites несовместимы между 0.9 и 0.10 (нас не затрагивает: используем классический ciphersuite).

**Риск:** 0.9.2 может быть подвержена перечисленным advisories; проверить применимость к 0.9.2 отдельно и планировать переход на 0.10 после стабильного релиза (`ADR-0005`, условие пересмотра).

---

## 2. Лицензии и зависимости

- `nexus-crypto` — Apache-2.0; OpenMLS — **MIT** (`LICENSE`).
- Транзитивно: **196 crates**, распределение:

| Лицензия | Кол-во |
|---|---|
| MIT OR Apache-2.0 (и эквиваленты) | 133 |
| Apache-2.0 | 25 |
| MIT | 11 |
| BSD-3-Clause | 7 |
| **MPL-2.0** | **4** (`hpke-rs`, `hpke-rs-crypto`, `hpke-rs-libcrux`, `hpke-rs-rust-crypto`) |
| прочие permissive | 16 |

- **GPL/AGPL: 0.** Единственный copyleft — MPL-2.0 в `hpke-rs*` (file-level copyleft; допустимо по `LICENSES.md`, изменения в этих файлах публикуются).
- Проверка: `cargo metadata` → сводка (`docs/stage2/measurements/rust-licenses.txt`).

---

## 3. Архитектура crate

```
crates/nexus-crypto/
├── src/lib.rs          Client: identity, KeyPackage, create/join, encrypt, process,
│                       add/remove, self_update, members, safety_number
├── src/attachment.rs   AES-256-GCM файл + manifest (key/nonce/sha256) внутри MLS
├── src/ffi.rs          C ABI: opaque NexusClient, NexusBuf, коды ошибок
├── examples/mls_fixture.rs  генератор фикстуры для Go-теста
└── tests/scenarios.rs  6 сценариев
```

**Модель:**
- Устройство = MLS leaf; `identity` — opaque device id (не телефон).
- Один `Client` = одно устройство; группы хранятся в `HashMap<Vec<u8>, MlsGroup>`.
- Ciphersuite: `MLS_128_DHKEMX25519_AES128GCM_SHA256_Ed25519`.
- `use_ratchet_tree_extension(true)` — Welcome самодостаточен (не нужен отдельный ratchet tree).
- Storage: `openmls_rust_crypto::OpenMlsRustCrypto` (in-memory) — **только для POC**.
- Приватные ключи не покидают `Client`; FFI не имеет функций экспорта ключей.

**Публичный API (Rust):**

```rust
Client::new(identity) -> Client
key_package() -> Vec<u8>
create_group(group_id) -> epoch
add_member(group_id, key_package) -> { commit, welcome, epoch }
join_group(group_id, welcome) -> epoch
encrypt(group_id, plaintext) -> mls_ciphertext
process(group_id, message) -> Application(bytes) | Proposal | Commit{epoch}
remove_member(group_id, leaf_index) -> commit
self_update(group_id) -> commit
epoch(group_id), members(group_id), safety_number(group_id)
```

---

## 4. Сценарии и результаты

Все 6 тестов проходят (`cargo test -p nexus-crypto`):

| Тест | Проверяет |
|---|---|
| `scenario_1_direct_chat` | A создаёт группу, B входит по Welcome, обмен в обе стороны, epoch 1 |
| `scenario_2_multi_device_add_rotate_remove` | B2 добавлен (Commit→B1, Welcome→B2), все читают; `self_update` B1 → epoch 3, A/B2 применяют; удаление B2 → epoch 4; B2 **не** расшифровывает новые сообщения |
| `scenario_3_recovery_and_abuse` | дубликат отклонён; out-of-order (m3→m2) работает; устаревшая эпоха отклонена; потеря локального состояния → ошибка; новое устройство не читает историю |
| `scenario_4_attachment` | AES-256-GCM, манифест внутри MLS, расшифровка, sha256, подмена байта/ключа отклонена |
| `safety_number_changes_with_membership` | safety number стабилен и меняется при добавлении участника |
| `ffi_smoke` | C ABI: создание клиента, KeyPackage, создание группы, освобождение буферов |

### 4.1. Ключевые наблюдения

1. **1:1 через MLS работает** без отдельного протокола: 2 устройства = 2 leaf.
2. **Multi-device естественен:** добавление устройства — `add_members` + Welcome; удаление — `remove_members` + Commit; B2 после удаления физически не может расшифровать новый epoch.
3. **Порядок:** MLS допускает out-of-order в пределах skipped keys; дубликат того же сообщения отклоняется (generation reuse) — приложение обязано дедуплицировать по `message_id`, а не полагаться на MLS.
4. **Устаревшая эпоха** даёт ошибку — серверу нельзя «догонять» клиента старыми commit'ами без явной логики.
5. **История:** новое устройство не получает старые сообщения; это подтверждено тестом и зафиксировано как политика.
6. **Вложения:** сервер видит только шифротекст; ключ и sha256 едут внутри MLS-сообщения.

---

## 5. Политика истории (зафиксировано)

- Новое устройство **не получает** историю автоматически.
- Передача истории — только отдельный механизм (шифрованный backup/архив, подписанный ключом пользователя), которого в POC нет.
- Удалённое устройство теряет доступ к новым сообщениям немедленно (новый epoch), но сохраняет то, что уже расшифровало — это неизбежно и должно быть честно описано в UI.
- PoC не реализует forward secrecy для уже сохранённых сообщений на устройстве (локальная БД — отдельная задача).

---

## 6. Мобильная интеграция

### 6.1. Компиляция

| Target | `cargo check` | Линковка |
|---|---|---|
| `x86_64-pc-windows-msvc` | ✅ | ✅ `.dll` + `.lib` |
| `aarch64-linux-android` | ✅ | ❌ `linker cc not found` (нет NDK) |
| `aarch64-apple-ios` | ✅ | ❌ `linker cc not found` (нужен macOS + Xcode) |

Точные ошибки:

```
error: linker `cc` not found
= help: pass the path of an Xcode installation via the DEVELOPER_DIR environment variable,
        or an SDK with the SDKROOT environment variable
```

**Вывод:** Rust-код **компилируется** под обе мобильные архитектуры (типы, зависимости, OpenMLS API совместимы). Финальная сборка `.a`/`.xcframework`/`.so` требует:

- Android: Android NDK (r27+), `cargo-ndk`, `ANDROID_NDK_HOME`;
- iOS: macOS + Xcode, `cargo build --target aarch64-apple-ios`, `xcodebuild -create-xcframework`;
- CI: macOS-runner для iOS, Linux/Windows + NDK для Android.

На текущем хосте (Windows, без NDK/Xcode) это невозможно — зафиксировано, не имитируется.

### 6.2. FFI-контракт

```c
typedef struct { uint8_t *ptr; size_t len; } NexusBuf;
typedef struct NexusClient NexusClient;

int32_t nexus_client_new(const uint8_t *identity, size_t len, NexusClient **out);
void    nexus_client_free(NexusClient *);
int32_t nexus_key_package(NexusClient *, NexusBuf *out);
int32_t nexus_create_group(NexusClient *, const uint8_t *gid, size_t, uint64_t *epoch);
int32_t nexus_add_member(NexusClient *, const uint8_t *gid, size_t,
                         const uint8_t *kp, size_t, NexusBuf *json_out);
int32_t nexus_join_group(NexusClient *, const uint8_t *gid, size_t,
                         const uint8_t *welcome, size_t, uint64_t *epoch);
int32_t nexus_encrypt(NexusClient *, const uint8_t *gid, size_t,
                      const uint8_t *pt, size_t, NexusBuf *out);
int32_t nexus_process(NexusClient *, const uint8_t *gid, size_t,
                      const uint8_t *msg, size_t, int32_t *kind, NexusBuf *out);
int32_t nexus_encrypt_file(const uint8_t *data, size_t, NexusBuf *ct, NexusBuf *manifest);
void    nexus_buf_free(NexusBuf);
const char *nexus_last_error(void);
```

Правила:
- 0 = успех, 1 = ошибка; текст — `nexus_last_error`.
- Буферы освобождаются `nexus_buf_free` (Swift `defer`, Kotlin `use`).
- `Mutex` внутри handle — вызовы сериализуются; для UI-потока нужен async-мост.
- Приватные ключи не экспортируются; нет функций `get_private_key`.

**Что не проверено:** реальная линковка в Swift/Kotlin, вызовы из Swift Package/Kotlin JNI, утечки через FFI, поведение при panic (нужен `catch_unwind`). Для production — UniFFI-генерация + аудит.

---

## 7. Ограничения и нерешённые проблемы

| # | Проблема | Следствие |
|---|---|---|
| C1 | Только in-memory storage | состояние теряется при рестарте; нужен SQLite/Keychain-backed StorageProvider |
| C2 | Нет персистентности групп | нельзя восстановить после kill приложения |
| C3 | Нет key transparency / cross-signing | MITM возможен, если пользователь не сравнил safety number |
| C4 | Нет backup/recovery | потеря устройства = потеря истории |
| C5 | Нет обработки fork/merge | редкие конфликты commit'ов не разрешаются |
| C6 | Нет ограничений на размер группы | не тестировали 100+ участников |
| C7 | FFI без `catch_unwind` | panic в Rust = UB на границе |
| C8 | 0.9.2 vs advisories 0.10 | требуется проверка и план обновления |
| C9 | Нет аудита крипто-обвязки | нельзя заявлять «безопасно» до внешнего аудита |

---

## 8. Вывод

POC B **достиг цели**: MLS работает на всех заявленных сценариях (1:1, multi-device, ротация, удаление, восстановление, вложения), лицензии чистые, мобильные таргеты компилируются. Кросс-линковка под iOS/Android невозможна на текущем хосте и требует NDK/Xcode — это зафиксировано как инфраструктурное требование, а не дефект кода.

**Рекомендация:** принять ADR-0005 (MLS/OpenMLS 0.9.2) с условиями: персистентный StorageProvider, UniFFI, аудит, план перехода на 0.10.
