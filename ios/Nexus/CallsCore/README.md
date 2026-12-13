# NexusCallCore — общее ядро звонка iOS + Android

Этот каталог — платформенно-нейтральный слой звонков. Один и тот же исходник
собирается двумя сборками:

| Сборка | Модуль | Как попадает |
|---|---|---|
| iOS-приложение (XcodeGen) | `Nexus` (вся папка `ios/Nexus/**`) | `ios/project.yml`: `sources: - path: Nexus` |
| Skip/Android + iOS-проход метаданных пакета | `NexusCallCore` | `Package.swift`: `.target(name: "NexusCallCore", path: "ios/Nexus", sources: [CallsCore/...])` |

Файлы ниже уровня `CallsCore/` перечислены в `Package.swift` явно. Поэтому
`PlatformIOS/NXCallPlatformIOS.swift` — **только iOS-приложение**: XcodeGen
компилирует его в модуль приложения, а Skip-пакет его не видит. Аналогично
`ios/Nexus/Features/Calls/**` (реализации LiveKit/CallKit/AVAudioSession/PushKit)
остаётся iOS-only и в пакет не входит.

## Файлы

| Файл | Что внутри | Кто собирает |
|---|---|---|
| `NXCallDomain.swift` | `NXCallPhase`, `NXCallPeer`, `NXCallMediaState`, `NXCallE2EEState`, `NXCallAudioRoute`, `NXCallAudioInterruption`, `NXCallEndReason`, `NXCallFailure`, `NXCallSession`, `NXCallText`, `NXCallLog` | iOS app + пакет |
| `NXCallPlatform.swift` | `NXCallMediaClient`, `NXCallPlatformAudio`, `NXCallPlatformNotifications`, `NXCallPlatformHaptics`, `NXCallStateObserving`, сборка `NXCallPlatform`, no-op реализации | iOS app + пакет |
| `NXCallE2EE.swift` | `NXCallE2EEKeyProviding`, `NXCallKeyProviderAdapter` (прямой проброс NexusCore `NXCallKeyProviding`), легаси `typealias NXCallE2EEKeyProvider` | iOS app + пакет |
| `NXCallTransport.swift` | протокол `NXCallTransport` + `NXCallAPITransport` (REST поверх `APIClient`, методы — в `NexusCore/Core/CallsClient.swift`) | iOS app + пакет |
| `NXCallService.swift` | единственная машина состояния `NXCallService` + TLS-наблюдение + E2EE-гейт + retirement ключа | iOS app + пакет |
| `PlatformIOS/NXCallPlatformIOS.swift` | iOS-сборка платформы: conformances к существующим классам, PushKit/фон/foreground, haptics, SwiftUI-видео, `NXCallPlatformIOS.shared` | **только iOS app** |

`NEXUS_IOS_APP` — условие сборки Xcode-таргета (задано в `ios/project.yml`).
По нему `NXCallService.shared` собирает iOS-платформу:

```swift
#if NEXUS_IOS_APP
static let shared = NXCallService(platform: NXCallPlatformIOS.shared)
#else
static let shared = NXCallService()   // Android подключает платформу в attach(platform:)
#endif
```

## Контракты

### Медиа (`NXCallMediaClient`)

```swift
func connect(url: URL, token: String, videoEnabled: Bool,
             callID: String, e2eeKey: Data?) async throws
func updateE2EEKey(_ key: Data) async throws   // default: throws unsupported
```

`callID` — явный, поэтому Android-мост привязывает MLS-ключ и фильтрует события
чужого звонка, а фабрика платформы (`NXCallPlatform.mediaFactory`) получает его
же. `e2eeKey` — только сырые 32 байта MLS, никогда строка. Без ключа слой
звонка не подключается (fail closed).

### Аудио (`NXCallPlatformAudio`)

Подмножество прежнего iOS-протокола `NXCallAudioSessionDriving`:
`isMediaAudioReady`, `onRouteChange`, `onInterruption`, `prepareForCall`,
`activateForMedia`, `deactivateForMedia`, `refreshRoute`, `setSpeaker`.
`NXCallAudioSession` уже ему удовлетворяет — conformance добавляется в
`PlatformIOS/NXCallPlatformIOS.swift` пустым расширением.

### Системный экран/уведомления (`NXCallPlatformNotifications`)

CallKit-отчёты (`reportIncoming/updateIncoming/reportOutgoing/reportConnected/
reportEnded/requestAnswer/syncMuted/reset`) + push-регистрация
(`startPushNotifications(api:)`/`stopPushNotifications()`) + жизненный цикл
(`installLifecycleObserver/removeLifecycleObserver`,
`beginRingingBackgroundTask/endRingingBackgroundTask`). Push/lifecycle имеют
default no-op, поэтому Android может подключить их позже. `reportEnded`
принимает платформенно-нейтральный `NXCallEndReason`; iOS-адаптер переводит его
в `NXCallKitEndReason`.

### E2EE (`NXCallE2EEKeyProviding`)

```swift
func exportCallKeyMaterial(groupId: String, callId: String,
                           expectedEpoch: UInt64?) throws -> NXCallKeyMaterial
func callKeyEnvelope(groupId: String, callId: String,
                     expectedEpoch: UInt64?) throws -> Data
func acceptCallKeyEnvelope(groupId: String, callId: String,
                           envelope: Data) throws -> NXCallKeyMaterial
func retireCallKey(callId: String)   // non-throwing, idempotent tombstone
```

Методы id-базированные (groupId/callId), а не `APICall`-базированные: терминальные
переходы и разбор envelope знают только id, а реконструировать `APICall` в них
нельзя. `NXCallKeyProviderAdapter` оборачивает `NXCallKeyProviding` из NexusCore
(`CryptoBridge`) 1:1 — меняется только тип, `CryptoBridge.swift` не трогаем.
`NXCallService` использует `exportCallKeyMaterial` перед connect (сырые байты,
`copyRawKeyAndZeroize`), вызывает `retireCallKey` на **каждом** терминальном
переходе (`finishEnded`/`mediaFailure`/`failStart`/`failAccept`/
`failImmediately`/`dismiss`/`detach`/`remoteAnsweredElsewhere`) и имеет
единственную точку входа для MLS-конверта: `handleCallKeyPayload(_:envelope:)`.

Легаси-замыкание `(APICall) -> Data?` (NexusApp сегодня, старые тесты)
сохранено как совместимость, но это **не** полноценный E2EE-провайдер: у него
нет эпохи, envelope и retire. Сервис вызывает его напрямую (не через
`NXCallE2EEKeyProviding`), строит медиа с сырым ключом и `epoch = 0`, поэтому
MLS-envelope подтвердить такой звонок не может: SDK-подтверждение E2EE
(`E2EEState.ok`) есть, а MLS-handshake — нет. Пока UI не показывает E2EE как
подтверждённый сверх того, что реально сказал SDK (docs/calls/E2EE.md §7.5,
§8.4), это осознанное ограничение переходного периода. `retireE2EEKey` в этом
пути молча ничего не делает: `keyProvider == nil`, MLS-реестра для tombstone
нет.

## Наблюдение за состоянием

* iOS: файл собирается в модуль приложения, где есть Combine. У сервиса
  по-прежнему есть `objectWillChange` (создаётся вручную, `send()` из
  `notifyStateChange`), поэтому `@ObservedObject` в `CallScreens`/`NexusApp`
  работает без правок.
* Android/Skip: Combine в Swift SDK нет. UI подписывается на
  `NXCallStateObserving` (`addStateListener`/`removeStateListener`) и заводит
  собственный `@Observable`-адаптер (Fuse требует `import SkipFuse` в файле,
  объявляющем `@Observable`).

## Что должны доделать платформенные задачи

### iOS (task-20, файлы ios/Nexus/Features/Calls/* + ios/Tests/CallTests.swift)

Сейчас iOS компилируется без правок адаптеров благодаря
`PlatformIOS/NXCallPlatformIOS.swift` (conformances добавлены расширениями).
Дальнейшие ожидаемые правки:

1. `LiveKitClient.swift` — перенести conformance `NXCallMediaClient` и
   `NXCallVideoViewProviding` внутрь адаптера, реализовать
   `updateE2EEKey(_:)`: `BaseKeyProvider.setKey(keyData:)` у живого
   `RoomOptions`-провайдера (ротация MLS-эпохи). Старый протокол
   `NXLiveKitCallClient` после этого можно удалить (или оставить typealias на
   `NXCallMediaClient`). Добавить `callID` в `NXLiveKitNativeClient.connect` —
   сейчас shim пробрасывает его в старый connect без хранения.
2. `CallKitManager.swift` — после обновления тестов удалить
   `NXCallKitEndReason`/`NXCallKitReporting` (их заменили `NXCallEndReason`/
   `NXCallPlatformNotifications`). Push/фон/foreground сейчас живут в
   `PlatformIOS/NXCallPlatformIOS.swift`; можно перенести в адаптер либо
   оставить там. Никаких изменений в состоянии звонка.
3. `CallAudioSession.swift` — после обновления тестов удалить
   `NXCallAudioSessionDriving` (заменён `NXCallPlatformAudio`).
4. `CallTests.swift` — точный минимум:
   * `RecordingMediaClient: NXLiveKitCallClient` → `NXCallMediaClient`;
     `connect(url:token:videoEnabled:e2eeKey:)` → добавить параметр
     `callID: String` (`func connect(url: URL, token: String, videoEnabled: Bool,
     callID: String, e2eeKey: Data?)`);
   * `RecordingCallKit: NXCallKitReporting` → `NXCallPlatformNotifications`
     (метод `reportEnded` принимает `NXCallEndReason`, а не
     `NXCallKitEndReason`);
   * `RecordingAudioSession: NXCallAudioSessionDriving` → `NXCallPlatformAudio`;
   * `makeService(...)`: `media: NXCallMediaClient?`, `mediaFactory: { _ in ... }`
     (фабрика теперь получает callID), а сервис собирать через
     `NXCallService(transport: transport, platform: NXCallPlatform(
     mediaFactory: ..., audio: ..., notifications: resolvedCallKit,
     haptics: NXCallPlatformHapticsNoop()))`; остальные параметры
     (`e2eeKeyProvider`, таймауты) не меняются.
   * Остальные тесты состояния/текста не меняются.
5. `NexusApp.swift`, `CallScreens.swift`, `VoIPPush.swift` — **правок не
   требуется**: `attach(api:me:e2eeKeyProvider:)`, `handleVoIPPush`,
   `remoteVideoView()/localVideoView()` и `@ObservedObject` сохранены.

### Android (task-18, Sources/NexusAndroid/** + Android/**)

1. `AndroidLiveKitCallClient`: заменить `AndroidCallMediaState` на общий
   `NXCallMediaState`, добавить `connect(url:token:videoEnabled:callID:e2eeKey:)`
   (callID уже есть в `init`) и `updateE2EEKey(_:)` = `rotateE2EEKey`.
2. Собрать `NXCallPlatform(mediaFactory:audio:notifications:haptics:)` и
   подключить через `NXCallService.shared.attach(api:me:keyProvider:platform:)`
   (или создать сервис designated init). Push/lifecycle/фон по умолчанию no-op;
   Android-звонок живёт в foreground service/Activity.
3. UI: адаптер `@Observable` (с `import SkipFuse`) поверх
   `addStateListener`; действия — `acceptIncoming`, `rejectIncoming`,
   `toggleMute/Speaker/Camera`, `flipCamera`, `endActiveCall`.
4. E2EE: провайдер — `NXCallKeyProviderAdapter(CryptoBridge)`; `e2eeKey` из
   `exportCallKeyMaterial` передавать сырыми байтами (AndroidLiveKitCallClient
   сам кодирует transport base64url). Ротация — `updateE2EEKey`.

### MLSChat (вне обоих scope, нужен отдельный владелец)

`NXCallService.handleCallKeyPayload(_:envelope:)` уже существует. Чтобы
handshake заработал, `ios/Nexus/Core/MLSChat.swift` должен после MLS-расшифровки
приложения, до JSON/UTF-8-ветки чата, вызвать для подходящего конверта
(`CryptoBridge.parseCallKeyEnvelope`) этот метод и не добавлять payload в
историю. Без этого конверт будет отброшен как нечитаемый чат-payload.

## Риски

* Skip собирает `NexusCallCore` как отдельный модуль; доступ к внутренним
  типам `NexusCore` (`APIClient`, `APICall`, `NXCallKey*`) держится на
  `-Xfrontend -disable-access-control` — тот же приём, что уже принят для
  `NexusAndroid`. Проверяется только CI (`android-apk`).
* `unsafeFlags` в `NexusCallCore` допустим лишь потому, что пакет — корневой
  (Skip сам его собирает), а не внешняя зависимость.
* Пока handshake-роутинг из MLSChat не подключён, `peerConfirmedEpoch` не
  участвует в гейте активации E2EE: иначе звонки нельзя было бы подтвердить.
  Это будет включено вместе с lifecycle-задачей.
* iOS-видео-мост (`remoteVideoView`/`localVideoView`) — расширение
  `NXCallService` в PlatformIOS-файле; при удалении shim его нужно перенести в
  iOS-адаптер.
