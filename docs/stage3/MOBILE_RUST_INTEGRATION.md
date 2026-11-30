# Mobile Rust Integration (Stage 3, Task 4)

**Статус:** частично. Компиляция под мобильные таргеты — да; реальная
линковка и smoke test на устройстве — **нет** (блокер среды).
**Код:** `crates/nexus-crypto/src/ffi.rs`, `include/nexus_crypto.h`
**ADR:** ADR-0013 (единый публичный интерфейс)

---

## 1. Что проверено фактически

| Проверка | Команда | Результат |
|---|---|---|
| Windows release-сборка | `cargo build --release -p nexus-crypto` | ✅ `nexus_crypto.dll` 3.1 MB, `.lib` |
| Android type-check | `cargo check --target aarch64-linux-android` | ✅ Finished |
| iOS type-check | `cargo check --target aarch64-apple-ios` | ✅ Finished |
| Android link | `cargo build --release --target aarch64-linux-android` | ❌ `linker cc not found` |
| iOS link | `cargo build --release --target aarch64-apple-ios` | ❌ `linker cc not found` |
| C ABI smoke | Rust integration test `ffi_smoke` | ✅ |
| Swift/Kotlin вызов | — | ❌ не выполнялось |

Точная ошибка линковки:

```
error: linker `cc` not found
= help: pass the path of an Xcode installation via the DEVELOPER_DIR environment variable,
        or an SDK with the SDKROOT environment variable
```

Для Android нужен **NDK** (`aarch64-linux-android-clang`), для iOS — **macOS +
Xcode**. На текущем Windows-хосте их нет, поэтому «реальная линковка» не
заявляется.

## 2. Что нужно для настоящей сборки

### Android

```bash
# NDK r27+, ANDROID_NDK_HOME
cargo install cargo-ndk
cargo ndk -t arm64-v8a -o app/src/main/jniLibs build --release -p nexus-crypto
# Kotlin: System.loadLibrary("nexus_crypto") + JNI-обёртка над C ABI
```

Требуется: `libnexus_crypto.so` для `arm64-v8a` (и `armeabi-v7a`/`x86_64` при
необходимости), JNI-класс с `external fun`, тест на эмуляторе/устройстве.

### iOS

```bash
rustup target add aarch64-apple-ios aarch64-apple-ios-sim
cargo build --release --target aarch64-apple-ios
cargo build --release --target aarch64-apple-ios-sim
xcodebuild -create-xcframework ...
```

Требуется macOS + Xcode; в CI — `macos-latest` runner.

## 3. C ABI vs UniFFI

| Критерий | C ABI (сейчас) | UniFFI |
|---|---|---|
| Языки | C/Swift/Kotlin через ручную обёртку | генерация Swift/Kotlin/Python |
| Типы | вручную (buf, enum int) | типобезопасно, enum/struct |
| Ошибки | код + строка | типизированные enum |
| Память | вручную `nexus_buf_free` | автоматически (ARC/JNI) |
| Версионирование | вручную | генерируется |
| Сложность | низкая для Rust, высокая для клиентов | выше для Rust, ниже для клиентов |
| Риск | ошибки ручного маринга | проверенный генератор |

**Решение (ADR-0013):** C ABI остаётся единственным **низкоуровневым**
интерфейсом Stage 3; UniFFI вводится в Stage 4 как генератор обёрток **поверх
тех же функций**, а не как второй независимый API. До этого клиенты не
считаются поддерживаемыми.

## 4. Контракт C ABI

См. `include/nexus_crypto.h`. Правила:

- `int32_t` 0/1; текст ошибки — `nexus_last_error()` (UTF-8, thread-local;
  **текущая реализация течёт** — см. SECURITY_REVIEW S6);
- `NexusBuf` освобождается `nexus_buf_free`;
- handle — `Mutex<Client>`; вызовы сериализуются, блокируют поток;
- приватные ключи не экспортируются;
- большие сообщения — один буфер (MLS application ≤ 64 KiB по протоколу);
- для UI нужен async-мост (Swift `Task`, Kotlin `Dispatchers.IO`).

## 5. CI (подготовлено, не выполнялось)

`.github/workflows/mobile.yml`:

- `android`: ubuntu + `android-actions/setup-android`, NDK, `cargo-ndk`,
  сборка `.so`, `nm -D` проверка символов;
- `ios`: `macos-latest`, `rustup target add`, сборка, `xcodebuild
  -create-xcframework`, smoke-компиляция Swift-обёртки.

В этой среде workflow не запускался; статус — «подготовлен».

## 6. Ограничения

| # | Ограничение |
|---|---|
| M1 | Нет проверенной линковки под Android/iOS |
| M2 | Нет JNI/Swift-обёртки и smoke-теста на устройстве |
| M3 | Нет бенчмарков на мобильном железе |
| M4 | Нет проверки Keychain/Keystore (ключ передаётся байтами) |
| M5 | `nexus_last_error` течёт память |
| M6 | Нет обработки `panic` на FFI-границе (`catch_unwind`) |
| M7 | Нет проверки размера стека/памяти при больших группах |

## 7. Следующие шаги (Stage 4)

1. Настроить macOS/NDK CI и **реально** собрать `.xcframework`/`.so`.
2. JNI-обёртка + Kotlin `CryptoCore` + instrumented test.
3. Swift Package с C-модулем + XCTest.
4. `catch_unwind` + `thread_local` ошибки.
5. Keychain/Keystore для master key и тест «после перезагрузки устройства».
