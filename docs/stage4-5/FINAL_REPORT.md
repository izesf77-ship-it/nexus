# Stage 4–5 Final Report

**Дата:** 2026-11-30
**Ветка:** `stage4-5` (от `ca4586f`)
**Статус:** Stage 4 — частично (backend chain работает, passkeys/WS/S3/APNs — нет).
Stage 5 — **не завершён**: iOS-код не собирался, IPA не создан, Actions не запускался.

## 1. Backend (Stage 4)

Реализовано: username+recovery регистрация (Argon2id), production-сессии (rotation,
reuse detection, WS ticket, revoke), устройства с Ed25519-сертификатами и отзывом,
KeyPackages (one-time), личные чаты, MLS-сообщения через outbox, sync/ack, read receipts,
контакты/блокировки/поиск, зашифрованные вложения (chunked, sha256, только ciphertext),
push-token storage, LocalBlobStore, `cmd/nexus-mvp`.

Не реализовано: Passkeys/WebAuthn, WebSocket в MVP, S3, APNs-отправка, редактирование/
удаление/реакции/ответы/пересылка, support/admin/moderation, OpenAPI sync.

## 2. iOS (Stage 5)

Создан каркас: XcodeGen-проект, SwiftUI экраны, APIClient, CryptoBridge над C ABI,
Keychain, unit-тесты. **Не собирался и не запускался** — на хосте Windows нет Xcode,
в GitHub-репозитории нет runner `xcode-27` (`total_count: 0`).

## 3. Тесты

- Go: `go test -p 1 ./...` — PASS (session 6, MVP chain 1, delivery 18, platform 7).
- Rust: без изменений, 40 PASS (Stage 3).
- iOS: не запускались.

## 4. Security advisories

Остаются: RUSTSEC-2026-0620, -0387, -0331, -0330 (OpenMLS 0.9.2 deps). Не закрыты —
production blocker. OpenMLS 0.9.2, обновление до 0.10 stable недоступно.
Go: 3 CVE закрыты ранее.

## 5. Мобильная линковка / сборка

- Rust: `cargo check` Android/iOS — OK (Stage 3); линковка требует NDK/Xcode.
- iOS Simulator build: не выполнялся.
- Release device build: не выполнялся.
- IPA: **не создан**.

## 6. GitHub Actions

Workflow `ios-unsigned-ipa.yml` подготовлен (runner `xcode-27`, fail-fast на версии Xcode,
Rust XCFramework, тесты, unsigned build, Payload IPA, manifest, SHA256).

Фактические запуски:
- `46392185075` — **ложный success**: xcodebuild упал (`nexus_crypto.h not found`),
  но `tee` скрыл exit code; IPA 1542 байта содержала только Info.plist.
- `46393310796` (после исправления workflow: pipefail, `-headers`, проверка бинарника
  и размера IPA) — на момент отчёта ещё выполнялся; итог не зафиксирован.
Ссылка: https://github.com/izesf77-ship-it/nexus/actions/runs/46392185075

Валидного IPA и SHA256 нет.

## 7. Артефакты

IPA: нет. SHA256: нет.

## 8. Остаточные риски

1. Открытые RUSTSEC в крипто-зависимостях — критично.
2. Passkeys не реализованы; вход по recovery key.
3. iOS не собран/не протестирован; FFI не линкован в приложение.
4. WS в MVP отсутствует (используется polling /sync).
5. Нет S3/APNs/аудита, нет независимого security audit.
6. OpenAPI не соответствует полностью.

## 9. Для первой закрытой альфы

1. OpenMLS 0.10 stable + полная регрессия.
2. WebAuthn/passkeys end-to-end + device certificates на клиенте.
3. Реальная сборка iOS на macOS/Xcode 27, линковка XCFramework, smoke на устройстве.
4. CI-runner `xcode-27` (self-hosted или замена метки) и успешный IPA.
5. WebSocket, S3, APNs, E2E с двумя клиентами.
'@
