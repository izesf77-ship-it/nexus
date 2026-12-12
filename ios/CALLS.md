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

## Что заблокировано: LiveKit SDK

Медиаканал реализован через протокол `NXLiveKitCallClient`
(`ios/Nexus/Features/Calls/LiveKitClient.swift`):

- `NXUnavailableLiveKitClient` — честная заглушка: `connect` сразу бросает
  ошибку `LiveKit Swift SDK не подключён к этой сборке: медиаканал
  недоступен, звонок невозможен`. Поэтому принять/начать звонок без SDK
  нельзя, и UI показывает `failed` с этой причиной, а вызванный звонок
  завершается на сервере (`POST /v1/calls/{id}/end`). Никакого «говорите» без
  медиа нет;
- `NXLiveKitNativeClient` — настоящий адаптер (Room/VideoView/
  `localParticipant.setCamera/setMicrophone`, поворот камеры через
  `CameraCaptureOptions(position:)`, видео через UIKit `VideoView` в
  SwiftUI-обёртке, маршрут звука через `AVAudioSession`), скомпилированный
  **только** при `canImport(LiveKit)`.

Причина, по которой SDK **не добавлен в сборку прямо сейчас**:

1. **Корневой `Package.swift` — это Skip-пакет**, который собирает общий
   `NexusCore` ещё и под Android. LiveKit Swift SDK тянет бинарный
   `LiveKitWebRTC`/XCFramework, CallKit/AVFoundation-зависимости и WebRTC
   C++-слой — на Android-таргете это не соберётся. Добавить его в корневой
   `Package.swift` нельзя, не сломав Android-сборку.
2. **В iOS-проекте (`ios/project.yml`, генерация XcodeGen)** добавить
   SwiftPM-пакет технически можно, но в этой среде **нет Xcode**: нельзя ни
   скачать/сконфигурировать бинарный XCFramework, ни проверить хоть одну
   строку адаптера, ни прибить версию SDK. Добавление непроверенной
   зависимости в единственный путь сборки iOS-приложения (`xcodegen` →
   `xcodebuild`) означало бы сломать сборку всем, кто её запускает, без
   возможности это увидеть здесь. Поэтому выбран безопасный вариант
   «протокол + честная заглушка + готовый нетронутый адаптер», как и
   допускает постановка задачи.

Что нужно, чтобы включить настоящее медиа (точные шаги для того, у кого есть
macOS-раннер с Xcode):

1. В `ios/project.yml` добавить пакет и зависимость таргета `Nexus`
   (SDK ставится только в iOS-приложение, не в корневой Skip-`Package.swift`):

   ```yaml
   packages:
     LiveKit:
       url: https://github.com/livekit/client-sdk-swift
       from: 2.21.0   # версию прибить и проверить на раннере
   targets:
     Nexus:
       dependencies:
         - framework: ../build/NexusCrypto.xcframework
           embed: false
         - package: LiveKit
   ```

   (Либо предсобранный `client-sdk-swift-xcframework` — тот же API, быстрее
   CI.)
2. `xcodegen generate` + `xcodebuild` на macOS: проверить, что
   `NXLiveKitNativeClient` компилируется против выбранной версии SDK
   (в README SDK v2: `Room(delegate:)`, `room.connect(url:token:)`,
   `localParticipant.setCamera(enabled:)`, `VideoView.track`; при отличиях
   поправить адаптер — он изолирован в одном файле).
3. Для CallKit-интеграции LiveKit: отключить автоматическую конфигурацию
   `AVAudioSession` и включать аудиодвижок в
   `provider(_:didActivate:)`/`provider(_:didDeactivate:)` (см. README SDK,
   раздел «Integration with CallKit»). Сейчас `NXCallKitManager` только
   фиксирует факт активации (`systemAudioActivated`) и не притворяется, что
   этого достаточно.
4. Проверить на двух устройствах реальный звонок; без `NEXUS_LIVEKIT_*` на
   сервере create/accept отвечают `503 livekit_unavailable`, и клиент так и
   пишет.

**Android-блокер:** ни LiveKit Swift SDK, ни CallKit/PushKit не существуют
для Android/Skip. Даже если SDK появится в iOS-проекте, Android-клиент нужно
реализовывать отдельно (`livekit/client-sdk-android` + ConnectionService), и
общий `NexusCore` его не покроет. Клиентские DTO звонков (`APICall` и т.п.)
лежат в `Core/API.swift`, который входит в общий Skip-таргет, поэтому
Android-приложение сможет использовать те же модели, когда получит серверный
контракт звонков.

**E2EE:** бэкенд в этой итерации не выдаёт прикладной ключ шифрования медиа
(`livekit` содержит только url/token/room/identity). Значит медиа защищено
только WebRTC DTLS-SRTP, без application-level E2EE. UI обязан и говорит это
прямо: «Медиа: WebRTC DTLS-SRTP, E2EE нет» на всех экранах звонка. Когда
сервер начнёт отдавать ключ/`E2EEOptions`, адаптер должен включить E2EE и
текст нужно поменять одновременно — обещать E2EE раньше нельзя.

## Тесты

`ios/Tests/CallTests.swift`:

- декодирование `APICall` из контрактного JSON, WS-варианта (`state`-алиас,
  `actor_id`) и `has_more`-истории;
- загрузка истории звонков через `GET /v1/calls/history` (DTO + сервис);
- `NXUnavailableLiveKitClient.connect` действительно бросает ошибку с той же
  причиной, что видит человек;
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
4. **Медиа-адаптер не проходил компиляцию** (нет LiveKit SDK в сборке и нет
   Xcode в текущей среде). Он изолирован под `#if canImport(LiveKit)` и не
   участвует в сборке; при подключении SDK его нужно проверить против
   выбранной версии.
5. **Группы/история**: групповые звонки не поддержаны бэкендом; история
   звонков реализована только на уровне API/DTO (`APIClient.callHistory`),
   отдельного экрана истории в этой итерации нет.
