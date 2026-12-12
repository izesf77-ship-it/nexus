# Звонки в iOS-приложении NEXUS

Документ описывает клиентскую часть звонков (`task-7`): что реализовано,
что физически заблокировано и как это включить. Backend-контракт —
`internal/mvp/calls.go`, `internal/mvp/call_tokens.go` и
`docs/calls/ARCHITECTURE.md` (task-6); пуш-контракт — `docs/push/` (task-8).
Клиент ничего не изображает: без сервера и без медиаканала UI показывает
настоящую ошибку, а не «звонок идёт».

## Что реализовано

### 1. Wire-модели и REST-клиент

- `ios/Nexus/Core/API.swift` — `APICall`, `APICallKind`, `APICallLiveKit`,
  `APICallHistoryPage`. Пути и поля совпадают с Go-структурами:

  | Метод | Путь | Тело |
  |---|---|---|
  | POST | `/v1/chats/{chat_id}/calls` | `{"kind":"audio"\|"video","client_call_id":"…"}` |
  | POST | `/v1/calls/{id}/accept` | `{}` |
  | POST | `/v1/calls/{id}/reject` | `{}` \| `{"reason":"declined"}` |
  | POST | `/v1/calls/{id}/cancel` | `{}` |
  | POST | `/v1/calls/{id}/end` | `{}` |
  | GET | `/v1/calls/{id}` | — (пока звонок жив, отдаёт свежий `livekit`) |
  | GET | `/v1/calls/history?before=&limit=` | — (`before` — call_id или RFC 3339) |

- `ios/Nexus/Core/CallsClient.swift` — методы `APIClient` для этих путей.
- `ios/Nexus/Core/Realtime.swift` — `RealtimeEvent.call: APICall?`: события
  `call.invite/accept/reject/cancel/end` приходят в существующий
  последовательный outbox-поток (`GET /v1/ws`). Пейлоад — тот же `APICall`
  плюс `state`-алиас статуса и `actor_id`; LiveKit-токена в WS нет —
  outbox долговечный, токен берётся `GET /v1/calls/{id}` (это и есть rejoin).
- «Занято» — это `409 {"code":"busy"}` на create (сервер не уточняет, кто
  занят); клиент показывает «вы или собеседник уже разговариваете», а не
  выдумывает статус.
- Групповой чат до звонка не доходит: бэкенд отвечает
  `409 calls_not_supported`, клиент показывает это же.

### 2. Машина состояний

`ios/Nexus/Features/Calls/CallService.swift` (`NXCallService`, `@MainActor`,
`ObservableObject`) — единственный владелец состояния звонка:

```
idle → outgoing → connecting → active → ended
         │           │           │
         └───────────┴───────────┴────→ failed (реальная причина)
incoming ── accept → connecting → active
         └─ reject → ended
```

- `active` наступает **только** когда сервер подтвердил accept/active **и**
  медиаканал реально подключился. До этого таймер не идёт.
- Исходящий дополнительно опрашивает `GET /v1/calls/{id}` раз в 3 с, если
  WS-событие потерялось (сеть/переподключение сокета): только серверный
  статус, никаких локальных догадок.
- Таймаут звонка (`ring_expires_at`, 30 с) закрывает экран, если серверное
  событие не дошло; сервер сам решает судьбу звонка.
- Повтор неудавшегося create идёт с тем же `client_call_id`, поэтому сервер
  не создаёт второй звонок (`duplicate: true`).
- Ошибки расшифровываются по кодам контракта: `busy`, `call_not_ringing`,
  `livekit_unavailable`, `calls_not_supported`, `blocked`, `http_404` (сервер
  ещё не поддерживает звонки) и т.д.

### 3. Экраны

`ios/Nexus/Features/Calls/CallScreens.swift` — полноэкранный слой поверх
всего приложения (`RootView`):

- **входящий**: аватар, имя/username, вид звонка, «Ответить»/«Отклонить»,
  отсчёт до таймаута;
- **исходящий**: «Вызываем…», отмена, состояние «создаём на сервере»;
- **соединение**: «Соединяем…», статус медиаканала, завершение;
- **активный аудио**: таймер длительности, имя, mute/динамик/завершение;
- **активный видео**: удалённое видео, локальное превью (зеркальное для
  фронтальной камеры), поворот камеры, mute, камера, завершение;
- **завершено**: причина (отменён/отклонён/не ответил/занято/завершён) и
  длительность разговора;
- **ошибка**: реальный текст (нет сети, сервер не поддерживает звонки,
  LiveKit не настроен, медиа недоступно) + «Повторить», если это имеет смысл.

Светлая/тёмная тема: палитра звонка собрана из `Color.nx(light:dark:)`;
видео всегда на чёрном. iPad (regular size class): крупнее аватар, шире ряд
управления, больше локальное превью.

Кнопки звонка: шапка личного диалога (`Features/Chat.swift`, аудио + видео)
и профиль человека (`Features/UserProfile.swift`). В группах и у
официального аккаунта кнопок нет — групповые звонки бэкенд пока не
поддерживает (`calls_not_supported`).

### 4. CallKit / PushKit

- `ios/Nexus/Features/Calls/CallKitManager.swift` — `#if canImport(CallKit)`:
  `CXProvider` + `CXCallController`, отчёты `reportNewIncomingCall`,
  `reportOutgoingCall(startedConnectingAt/connectedAt)`,
  `reportCall(endedAt:reason:)`, действия answer/end/mute из системного
  экрана переводятся в `NXCallService`. Без CallKit (Skip/Android) — no-op
  реализация с тем же API.
- `ios/Nexus/Features/Calls/VoIPPush.swift` — `#if canImport(PushKit)`:
  `PKPushRegistry`, VoIP-токен уходит на `PUT /v1/devices/{id}/push-token`
  с `{"provider":"apns","token":"…","environment":"sandbox|production","voip":true}`.
  Сервер хранит VoIP- и alert-токены раздельно, токены не затирают друг
  друга. Входящий VoIP-push несёт только `kind`/`call_id`/`chat_id` (ADR-0009):
  имя собеседника догружается `GET /v1/calls/{id}`; если сервер не ответил,
  имя остаётся неизвестным («Входящий звонок»), а не выдумывается.
  Для VoIP-push CallKit-отчёт делается до `completion()` (требование iOS).
- `ios/project.yml`: `UIBackgroundModes: [remote-notification, voip, audio]`.
- Статус VoIP-регистрации (`NXVoIPRegistrationState`) честный: успех — только
  после подтверждения сервером; ошибка — с причиной. На этой итерации
  серверный обработчик `/push-token` **ещё не расширен** полями
  `environment`/`voip` (integration point task-8). До этого APNs-регистрация
  VoIP-токена будет получать `400 invalid_request`, и это ожидаемо видно в
  логе/состоянии. **Unsigned IPA не может использовать APNs вообще** —
  PushKit требует подписанный билд с `aps-environment` entitlement и
  VoIP background mode; CI-сборка без подписи не зарегистрирует VoIP-push.

## LiveKit SDK подключён

Медиаканал реализован через протокол `NXLiveKitCallClient`
(`ios/Nexus/Features/Calls/LiveKitClient.swift`):

- `NXLiveKitNativeClient` — настоящий адаптер на официальном LiveKit Swift SDK,
  скомпилированный при `canImport(LiveKit)`;
- `NXUnavailableLiveKitClient` — честная заглушка для сборки без SDK: `connect`
  сразу бросает ошибку с причиной, звонок завершается на сервере, никакого
  «говорите» без медиа нет.

### Версия и упаковка

| Что | Значение |
|---|---|
| Пакет | `https://github.com/livekit/client-sdk-swift` |
| Версия | **2.21.0** — последний стабильный релиз (2026-12-07) |
| Пин | `exactVersion: 2.21.0` в `ios/project.yml`, без `from:` |
| Продукт SwiftPM | `LiveKit` (E2EE — часть этого модуля, отдельного продукта нет) |
| Транзитивные бинари | `LiveKitWebRTC` 150.7871.10 (dynamic XCFramework), `LiveKitFFI` 0.13.4 |
| Минимальная платформа SDK | iOS 13 (`Package.swift`); приложение — iOS 17 |
| Xcode | SDK требует Xcode 26+ (Swift 6.2); CI приложения — Xcode 27, собственный CI SDK гоняет `runs-on: xcode-27` |

SDK ставится только в iOS-приложение (`ios/project.yml` → XcodeGen →
xcodebuild). В корневой `Package.swift` его добавлять нельзя: это Skip-пакет,
который собирается ещё и под Android, а LiveKit тянет бинарный
`LiveKitWebRTC`/`RustLiveKitFFI` и Apple-only API. Android-клиент звонков
по-прежнему нужно реализовывать отдельно (`livekit/client-sdk-android`).

### Что делает адаптер

- `Room(delegate:roomOptions:)` + `room.connect(url:token:)`, `disconnect()`;
- микрофон включается всегда (`setMicrophone(enabled:)`), камера — только у
  видеозвонка (`setCamera(enabled:captureOptions:)`), старт с фронтальной;
- `flipCamera()` переключает `.front`/`.back` и откатывает позицию, если новая
  камера не поднялась (раньше всегда ставилась задняя);
- удалённое видео: `RoomDelegate.didSubscribeTrack` → `VideoView.track`;
  локальное превью — публикация локального трека; отписка или уход
  собеседника гасят область, а не оставляют «застывший» кадр;
- `setSpeaker(enabled:)` переключает
  `AudioManager.shared.isSpeakerOutputPreferred` (а не только
  `overrideOutputAudioPort`), а после connect маршрут по умолчанию совпадает с
  UI: видео — динамик, аудио — разговорный динамик;
- переподключение: quick reconnect (`didStartReconnectWithMode` /
  `didCompleteReconnectWithMode`) показывает «Подключаем медиа…» и возвращает
  `connected`; окончательная потеря соединения (`didDisconnectWithError`)
  завершает звонок ошибкой, а не делает вид, что разговор продолжается;
- ошибки SDK не выдумываются: причина `connect`/публикации трека показывается
  человеку как есть.

### E2EE

`connect` принимает необязательный общий ключ `Data` (`e2eeKey`). Если ключ
передан, комната создаётся с
`RoomOptions(encryptionOptions: EncryptionOptions(keyProvider: BaseKeyProvider(isSharedKey: true)))`,
а key material кладётся через `BaseKeyProvider.setKey(keyData:)` — raw bytes,
без превращения в строку. В 2.21.0 `E2EEOptions` объявлен deprecated,
актуальный API — `EncryptionOptions`; он шифрует и медиа, и data-каналы (в
звонке data-каналы не используются). `E2EEState.ok` от SDK переводит
`NXCallSession.isE2EE = true`, и только после этого UI пишет
«E2EE (общий ключ)». Ключ не логируется, не сохраняется в `NXCallSession` и
живёт до `disconnect()`: локальная копия стирается сразу после передачи SDK.

**Чего ещё нет (точный блокер, без выдумок):** сервер звонков прикладной ключ
не выдаёт — `APICallLiveKit` содержит только `url/token/room/identity`
(`ios/Nexus/Core/API.swift`, `internal/mvp/calls.go`). Поэтому
`NXCallE2EEKeyProvider` по умолчанию возвращает nil, медиа защищено только
DTLS-SRTP, и подпись на всех экранах — «E2EE нет». Чтобы включить E2EE,
серверу нужно раздавать участникам один и тот же общий ключ (например,
base64-поле в ответе `GET /v1/calls/{id}`): декодировать его в
`NXCallService.init(e2eeKeyProvider:)` — UI и E2EE включатся одновременно.
Все участники звонка обязаны включить E2EE с тем же key material: клиент без
ключа не расшифрует медиа.

### CallKit и звук (остаётся задачей)

LiveKit SDK сам конфигурирует `AVAudioSession`. Полная схема из README SDK для
CallKit — `AudioManager.shared.audioSession.isAutomaticConfigurationEnabled =
false` + `AudioManager.shared.setEngineAvailability(.none/.default)` в
`provider(_:didActivate:)`/`provider(_:didDeactivate:)` — требует, чтобы ответ
из приложения тоже шёл через `CXAnswerCallAction`, а не только через кнопку
внутри приложения. Пока SDK управляет сессией сам, а `NXCallKitManager`
фиксирует факт активации (`systemAudioActivated`). Это нужно проверить
реальным звонком на двух устройствах; в симуляторе камера не публикуется
(LiveKit: iOS Simulator limitation).

### CI-проверка упаковки

`ios/scripts/verify-livekit-frameworks.sh --ipa <file.ipa>` (запускается из
корня репозитория) проверяет:

- `ios/project.yml` и сгенерированный `Nexus.xcodeproj` пинят
  `client-sdk-swift` через `exactVersion: 2.21.0` (никаких `from:`);
- `Package.resolved` содержит ровно `2.21.0` плюс транзитивные
  `webrtc-xcframework` 150.7871.10 и `livekit-ffi-xcframework` 0.13.4;
- в бинаре приложения есть `NXLiveKitNativeClient` (значит `canImport(LiveKit)`
  был true, а не заглушка) и линковка `LiveKitWebRTC.framework`;
- в `Payload/Nexus.app/Frameworks/` лежит `LiveKitWebRTC.framework` с
  arm64-слайсом.

Сниппет для workflow (main добавляет после упаковки IPA):

```yaml
      - name: Verify LiveKit SDK packaging
        run: |
          set -euo pipefail
          bash ios/scripts/verify-livekit-frameworks.sh --ipa "$IPA_NAME"
```

## Тесты

`ios/Tests/CallTests.swift`:

- декодирование `APICall` из контрактного JSON, WS-варианта (`state`-алиас,
  `actor_id`) и `has_more`-истории;
- загрузка истории звонков через `GET /v1/calls/history` (DTO + сервис);
- `NXUnavailableLiveKitClient.connect` действительно бросает ошибку с той же
  причиной, что видит человек;
- `testLiveKitSDKIsLinkedIntoTheIOSBuild`: `canImport(LiveKit)` реально
  включён в iOS-сборке, а `LiveKitSDK.version` равен запиненному 2.21.0 —
  тест падает, если XcodeGen/резолв молча потеряет пакет и звонки уйдут в
  заглушку;
- E2EE-проводка без живого LiveKit: общий ключ из `e2eeKeyProvider` доходит
  до медиа-клиента, в `NXCallSession.isE2EE` попадает только после
  подтверждения SDK, а без ключа клиент получает nil;
- машина состояний на транспорте-заглушке: create → call.accept → медиа
  недоступно ⇒ `failed` + `POST /end`; invite → reject ⇒ `ended` +
  `POST /reject`; invite → accept ⇒ медиа не поднялось ⇒ `failed` +
  `POST /end` (нет «успешного» звонка без медиа);
- коды ошибок сервера и форматирование длительности.

Запуск (на macOS с Xcode): `cd ios && xcodegen generate && xcodebuild test
-scheme Nexus -destination 'platform=iOS Simulator,name=iPhone 16'`.

## Риски

1. **Контракт с бэкендом ещё пишется параллельно.** Имена полей зафиксированы
   в `internal/mvp/calls.go`; если они изменятся, сломается декодирование —
   но не сборка. DTO читает `status`/`state`, поэтому переименование статуса
   не превратит звонок в «активный».
2. **Push-контракт `/push-token` расширяется task-8.** До его мерджа
   VoIP-регистрация будет получать 400 — это видно в состоянии/логе, а не
   выдаётся за успех.
3. **CallKit без подписи/entitlement** может не показать системный экран, а
   PushKit вообще не работает в unsigned IPA. Приложение от этого не врёт:
   внутриприложенческий экран звонка остаётся источником истины, а ошибки
   логируются.
4. **Медиа-адаптер проверен по исходникам запиненного SDK, но не собран
   локально** (в этой среде нет Xcode). CI обязателен: он компилирует
   `canImport(LiveKit)`-ветку, гоняет unit-тест на влинкованную версию и
   проверяет упаковку `LiveKitWebRTC.framework` скриптом выше. Остаточные
   риски — реальный звонок на двух устройствах, координация `AVAudioSession`
   с CallKit (см. выше) и поведение WebRTC-бинаря на iOS 17+.
5. **Группы/история**: групповые звонки не поддержаны бэкендом; история
   звонков реализована только на уровне API/DTO (`APIClient.callHistory`),
   отдельного экрана истории в этой итерации нет.
