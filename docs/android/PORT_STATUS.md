# NEXUS Android — состояние порта

Ветка `android/skip-fuse`. iOS-ветка `stage4-5` не менялась: все Android-правки
лежат здесь, а общий код вынесен так, чтобы iOS продолжал собираться из тех же
файлов.

## Что реально общее

| Слой | Где лежит | Кто использует |
| --- | --- | --- |
| REST-клиент, модели, realtime | `ios/Nexus/Core/API.swift`, `Models.swift`, `Realtime.swift`, `FeedAPI.swift`, `Media.swift` | iOS и Android (один и тот же файл, не копия) |
| Формат escrow и ключ восстановления | `Core/Escrow.swift`, `Core/RecoveryKey.swift`, `Core/CryptoPrimitives.swift` | iOS и Android |
| Правила переписки поверх MLS | `Core/MLSChat.swift` | Android; iOS пока использует свою копию в `App/NexusApp.swift` |
| MLS, шифрование состояния | `crates/nexus-crypto` (Rust), `Core/CryptoBridge.swift` | iOS и Android |
| Палитра | iOS — `Design/NexusTheme.swift`, Android — `Sources/NexusAndroid/Theme.swift` | значения одни и те же, механизмы разные |

`Package.swift` собирает `NexusCore` из перечисленных файлов поимённо. Это
сделано намеренно: файл, который тянет UIKit или CryptoKit, не может случайно
попасть в Android-сборку — он просто не указан в списке.

## Что сделано на Android

- Заставка с брендовым градиентом.
- Вход по имени и ключу восстановления: `auth_secret` → `POST /v1/recovery/fetch`
  → распечатывание escrow → сертификат устройства Ed25519 → `POST /v1/auth/login`
  с билетом. Тот же аккаунт, что на iOS, потому что ключ аккаунта один и тот же.
- Список чатов из `GET /v1/chats` с непрочитанными и превью.
- Экран переписки: история из `GET /v1/chats/{id}/messages`, расшифровка MLS,
  отправка текста конвертом `mls_application`, «часики» и ошибка отправки.
- Действия с сообщением: ответ с цитатой (`reply_to`), реакции (одна на
  человека), правка новым MLS-конвертом, удаление, копирование и пересылка
  текста с подписью «Переслано от …» внутри шифротекста.
- Группы: создание с названием и участниками, ростер для подписи цитат.
- Профиль с QR-кодом и ссылкой-приглашением, поиск по `@username`,
  официальный канал отдельной вкладкой, нижняя навигация.
- Тёмная и светлая темы по системной схеме.

## Чего ещё нет

- Медиа, голосовые и стикеры. Причина техническая: `Core/MediaCipher.swift`
  построен на CryptoKit и UIKit, а потоковый AES-256-GCM (формат NXMF v1) в
  Android-сборке пока не на чем запустить — нужен либо FFI в `nexus-crypto`,
  либо отдельная реализация на JNI.
- Регистрация, OTP и восстановление аккаунта в интерфейсе. Вход работает только
  для аккаунта, у которого уже есть escrow (то есть созданного в iOS-сборке).
- «Избранное». Такой функции нет ни в iOS-приложении, ни на сервере: чтобы она
  появилась, нужен эндпоинт, а менять продовый backend в этой задаче запрещено.
- Push (FCM).
- Постоянный вход: seed аккаунта живёт в памяти и появляется заново при каждом
  входе. Поэтому ключ хранилища MLS выводится из seed и на диск не пишется
  вообще (`Sources/NexusAndroid/DerivedSecretStore.swift`). Android Keystore
  понадобится, когда появится «остаться в системе»: тогда между запусками надо
  будет держать seed, и его надо заворачивать ключом Keystore.

## Криптография

Android не использует JNA и не переписывает MLS на Kotlin: Swift-код вызывает
C ABI Rust-ядра напрямую, как на iOS. Пять примитивов, которых на Android нет в
CryptoKit, добавлены в тот же крейт:

```
nexus_ed25519_public   nexus_ed25519_sign   nexus_hkdf_sha256
nexus_sha256           nexus_chacha20poly1305_seal   nexus_chacha20poly1305_open
```

Совпадение с iOS проверяется не на глаз, а векторами:
`crates/nexus-crypto/tests/platform_crypto.rs` — RFC 8032 (Ed25519), RFC 5869
(HKDF), RFC 8439 (ChaCha20-Poly1305), плюс проверка, что подмена любого байта в
escrow приводит к отказу.

## Сборка

```bash
ABIS=arm64-v8a bash scripts/build-android-rust.sh   # .so в jniLibs
cd Android && gradle :app:assembleDebug
```

CI: `.github/workflows/android-apk.yml` на раннере `xcode-27` (Swift SDK для
Android ставится только на macOS). Артефакт — `nexus-android-<version>-build-<n>.apk`
плюс `.sha256` и `-manifest.json`.
