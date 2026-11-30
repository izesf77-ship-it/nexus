# MLS Persistence (Stage 3, Task 1)

**Статус:** реализовано и протестировано
**Код:** `crates/nexus-crypto/src/storage.rs`, `crates/nexus-crypto/src/lib.rs`
**Тесты:** `crates/nexus-crypto/tests/persistence.rs` (12 тестов)

---

## 1. Проблема

Stage 2 использовал `openmls_rust_crypto::OpenMlsRustCrypto` со встроенным
`MemoryStorage`: состояние MLS (ratchet, эпохи, KeyPackages) терялось при
завершении процесса. В production это означает потерю истории и невозможность
расшифровать новые сообщения после перезапуска приложения.

## 2. Что сериализует OpenMLS, а что — мы

OpenMLS сам сериализует все MLS-объекты и складывает их в
`StorageProvider` как пары `(key, value)` (см. `openmls_traits::storage`).
`MemoryStorage` — это `HashMap<Vec<u8>, Vec<u8>>` (поле `values` публичное).

Поэтому NEXUS **не изобретает формат MLS-состояния**: мы сохраняем ровно те
байты, которые библиотека записала. Наш формат — только контейнер:

```
magic   "NXMS" (4)
version u16 BE (сейчас 1)
nonce   12 байт (случайный на каждый commit)
cipher  AES-256-GCM(plaintext, key, nonce, aad = magic||version)
plain   count u32 | (klen u32, vlen u32, key, value)*
```

`AAD` привязывает заголовок: смена версии или magic ломает аутентификацию.

## 3. Шифрование и ключ

- **AES-256-GCM** (проверенный AEAD, крейт `aes-gcm`), ключ 32 байта.
- Ключ создаётся хостом (iOS Keychain / Android Keystore) и передаётся в
  `Client::create/open` как `&[u8; 32]`. В Rust он хранится в `Zeroizing`.
- **Ротация:** `Client::rekey(new_key)` перечитывает состояние, шифрует новым
  ключом и атомарно заменяет файл; старый ключ после этого не открывает файл.
- **Потеря/повреждение ключа:** открыть состояние невозможно, возвращается
  `Error::Storage`. Это ожидаемое поведение: без ключа нет доступа к MLS.
- На диске нет ни приватных ключей, ни открытого текста; ключ не пишется в
  файл, логи и конфигурацию.

## 4. Атомарность

`PersistentState::save`:

1. сериализует карту;
2. шифрует;
3. пишет во временный файл в **той же директории** (`create_new`);
4. `fsync` файла;
5. атомарно заменяет целевой файл:
   - Unix — `rename(2)`;
   - Windows — `ReplaceFileW` (обычный `rename` не перезаписывает файл и
     падал с `Access denied` — найдено тестами);
6. на Unix — `fsync` директории (best effort).

Один писатель на файл: рядом создаётся `<name>.lock`, берётся
`try_lock_exclusive` (`fs2`). Второй `open` того же состояния возвращает
ошибку «already open», а не теряет обновления.

## 5. Транзакционная модель

Каждая мутирующая операция (`create_group`, `add_member`, `join_group`,
`encrypt`, `process`, `remove_member`, `self_update`, `key_package`) выполняется
так:

```
snapshot := storage.clone()
result   := MLS operation
if result ok: persist(snapshot_new)  // иначе rollback
if persist failed: restore(snapshot) and reload group; return error
return result only after successful persist
```

Следствия:

- **Исходящее:** ciphertext возвращается вызывающему только после успешной
  записи состояния. Если запись не удалась — сообщение не будет отправлено.
- **Входящее:** `process` возвращает `Ok` только после фиксации. Серверу
  нельзя подтверждать обработку до этого.
- При ошибке группа перезагружается из последнего сохранённого состояния
  (`MlsGroup::load`), поэтому ratchet не «уезжает» вперёд.

**Найденный дефект:** `key_package()` генерирует приватную часть KeyPackage в
storage, но не сохранял её. После перезапуска Welcome падал с
`NoMatchingKeyPackage`. Исправлено: `key_package` теперь транзакционный
(`transaction_global`) и коммитит состояние.

## 6. Публичный API

```rust
Client::create(identity, path, key_32) -> Client   // новый файл состояния
Client::open(identity, path, key_32)   -> Client   // после перезапуска
Client::rekey(new_key_32)              -> ()
Client::is_persistent()                -> bool
```

FFI-аналоги: `nexus_client_create`, `nexus_client_open`, `nexus_client_rekey`
(см. `include/nexus_crypto.h`).

## 7. Тесты (12)

| Тест | Проверяет |
|---|---|
| `state_survives_restart_and_ratchet_continues` | перезапуск A и B, продолжение ratchet в обе стороны |
| `wrong_key_is_rejected` | неверный ключ → Storage error |
| `corruption_is_detected` | порча байта → аутентификация не проходит |
| `truncation_is_detected` | обрезанный файл → ошибка |
| `unsupported_schema_version_is_rejected` | версия 99 → понятная ошибка |
| `foreign_identity_state_is_rejected` | файл другого устройства |
| `second_writer_is_rejected` | конкурентный доступ |
| `rekey_preserves_state` | старый ключ не работает, новый работает |
| `many_operations_with_periodic_restarts` | 40 сообщений с рестартами каждые 10 |
| `missing_state_file_cannot_be_opened` | нет файла |
| `failed_commit_rolls_back_encrypt` | инъекция сбоя записи: rollback, ratchet не сдвинут |
| `failed_commit_rolls_back_process_and_retry_succeeds` | сбой записи при приёме → повтор успешен |

Тесты с инъекцией сбоя запускаются с feature `test-faults`.

## 8. Ограничения

| # | Ограничение | Следствие |
|---|---|---|
| P1 | Полная перезапись состояния на каждую операцию | O(размер состояния); для MVP приемлемо, для больших групп нужен WAL/SQLite |
| P2 | Один писатель на файл | нельзя два процесса; мобильное приложение — один процесс |
| P3 | Нет инкрементальных миграций | только v1; при смене формата нужна явная миграция |
| P4 | Нет backup/экспорта в UI | `export`/`inspect` есть в API, но продуктовая функция отсутствует |
| P5 | Потеря ключа = потеря состояния | нужна recovery-политика (Keychain/Keystore + backup) |
| P6 | Нет проверки свободного места/квоты | ошибка записи обрабатывается, но UX не описан |
| P7 | Ключ в памяти процесса | приемлемо для мобильного приложения; на desktop — отдельная модель |

## 9. Следующие шаги

1. Перейти на SQLite/SQLCipher StorageProvider при росте состояния (P1).
2. Добавить схему миграции v1→v2 с тестом на старом файле.
3. Подключить Keychain/Keystore в нативных клиентах (Stage 4).
4. Решить продуктовую политику backup (iCloud/Google encrypted backup).
