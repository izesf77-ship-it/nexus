# LiveKit на Android (Skip Fuse)

Состояние слоя звонков для Android: platform-часть (Kotlin + LiveKit Android
SDK), E2EE-ключ звонка, Swift-фасад и адаптер в общий контракт звонка.
Документ описывает точную версию SDK, E2EE-контракт, что проверено локально,
что осталось, и почему общий `NXCallService` пока физически не входит в
Android-таргет (раздел 10).

**Коротко:** Kotlin-слой звонка с настоящим LiveKit Room, публикацией
микрофона/камеры, удалённым видео, reconnect'ом, lifecycle и **обязательным
E2EE** (без 32-байтного MLS-ключа звонок не начинается) — реализован и
скомпилирован локально против реального `io.livekit:livekit-android:2.32.0`
(Kotlin 2.1.20, 19 классов, exit 0). Транспорт E2EE-ключа проверен JVM-тестом
(15 проверок). Общий `NXCallService`/`CallScreens` из `ios/Nexus/Features/Calls`
в Android-таргет не входит — это Skip-блокер (раздел 10); поэтому общий слой
пока подключается через готовый адаптер `AndroidLiveKitCallClient`, который
запускает настоящий Android-экран звонка, а не рисует заглушку. Полная
Skip/AGP-сборка APK здесь не запускается (Windows, нет Xcode/Skip), APK —
build gate CI (раздел 7).

## 1. Архитектура: почему именно так

В Skip Fuse (модуль `NexusAndroid`, `mode: 'native'`) есть три поддержанных
способа дотянуться до Kotlin (https://skip.dev/docs/modes/#bridging):

| Способ | Направление | Что требует | Годится ли |
|---|---|---|---|
| `@bridge` / `bridging: true` | Swift API → Kotlin | Пометить Swift-типы, собрать Kotlin-обёртки | нет: нужен обратный вызов |
| Транспилируемый (Lite) модуль с `bridging: true` и `#if SKIP` | Swift API ↔ Kotlin | Отдельный `mode: 'transpiled'` модуль в `Package.swift` | да, но это новый модуль + правки корневого `Package.swift` (вне скоупа) |
| `AnyDynamicObject` (SkipFuse) | Swift → любые Kotlin/Java статики | Ноль конфигурации; вызовы не проверяются компилятором | **выбран**: так уже работает `MediaBridge`/`AndroidBridge.swift` |

Схема звонка (E2EE включён в путь, отдельного незашифрованного пути нет):

```
SwiftUI (Fuse, нативный Swift)            Kotlin / Android
──────────────────────────────            ─────────────────────────────────
NXCallService (общий NexusCallCore — единственная state machine;
  android UI зовёт его из ChatView/Profile/NXCallScreen)
  ├─ APICall.livekit {url, token}, callID = APICall.id
  ├─ E2EE-ключ: CryptoBridge (MLS exporter, общий NexusCore) через
  │  NXCallKeyProviderAdapter — сырые 32 байта доходят до медиа-клиента
  └─ NXCallPlatform(
        mediaFactory: AndroidLiveKitCallClient(callID:),
        audio: AndroidCallAudio, notifications: AndroidCallNotifications)
       │
       ▼
AndroidLiveKit.launchCall(url, token, callID, …,
                          e2eeKeyBase64URL) -> Boolean
                                          └► LiveKitBridge (object, @JvmStatic)
                                               ├─ fail closed: нет callID/ключа →
                                               │  error + ended(e2ee_key_missing),
                                               │  Activity не открывается
                                               └► Intent → LiveKitCallActivity
                                                    ├─ fail closed и для adb-запуска
                                                    ├─ разрешения в рантайме
                                                    ├─ LiveKitCallService (FGS)
                                                    └─ LiveKitCallSession
                                                         ├─ LiveKitE2EE.buildOptions(key)
                                                         │   BaseKeyProvider(BITS_128)
                                                         │   rtcKeyProvider.setSharedKey(0, raw)
                                                         ├─ LiveKit.create(ctx, RoomOptions(
                                                         │      e2eeOptions = ...))
                                                         ├─ room.connect(url, token)
                                                         ├─ setMicrophoneEnabled / setCameraEnabled
                                                         ├─ SurfaceViewRenderer remote+local
                                                         ├─ audioSwitchHandler (route/focus)
                                                         ├─ RoomEvent'ы (Connected/Reconnecting/
                                                         │  TrackSubscribed/TrackE2EEStateEvent/…)
                                                         └─ JSON-очередь событий
Swift опрашивает           ◄──────────── LiveKitBridge.takeEvents()
AndroidLiveKit.drainEvents()
AndroidLiveKitCallClient (реализация общего NXCallMediaClient:
  onStateChange(NXCallMediaState)/onRemoteVideoChanged/onLocalVideoChanged/
  onE2EEStateChange(NXCallE2EEState); платформенные хуки onCallEnded,
  onAudioRouteChanged, onAudioInterruption)
```

Почему Activity, а не SwiftUI-экран: SwiftUI в Fuse рендерится нативно и не
умеет вставлять `android.view.View`, поэтому `SurfaceViewRenderer` (удалённое
и локальное видео) может жить только в обычной Android-иерархии View. Это тот
же компромисс, что у кружков (`VideoNoteRecordActivity`): Swift запускает
экран Intent'ом, а состояние/события забирает опросом. Колбэки в обратную
сторону через `AnyDynamicObject` не передаются — поэтому события копятся в
синхронизированной JSON-очереди и забираются `takeEvents()`.

Почему E2EE делается в Kotlin, а ключ выводится в Swift: MLS-ядро и его
C ABI (`nexus_export_call_key`) уже доступны Android-таргету через общий
`NexusCore.CryptoBridge.exportCallKey(groupId:callId:)` (тот же Swift-файл,
что компилирует iOS). Kotlin не выводит ключ заново — он только валидирует,
передаёт сырые байты в frame cryptor и стирает. Так один и тот же MLS-ключ
получает и iOS-адаптер, и Android.

## 2. SDK: точная версия и транзитивные артефакты

Прибито в `Android/app/build.gradle.kts`:

```
io.livekit:livekit-android:2.32.0
```

Обоснование: это `release` в maven-metadata Maven Central на 2026-12-09;
AAR-метаданные (`META-INF/com/android/build/gradle/aar-metadata.properties`)
требуют `minCompileSdk=1`, `minAndroidGradlePluginVersion=1.0.0` — совместимо
с нашим compileSdk 37.1 / AGP 9. Kotlin-метаданные SDK собраны Kotlin 1.9.25
(POM `kotlin-stdlib-jdk7:1.9.25`), т.е. читаются компилятором Skip.

Транзитивно (проверено по Gradle module metadata 2.32.0 и содержимому AAR):

| Артефакт | Версия | Что даёт |
|---|---|---|
| `io.github.webrtc-sdk:android-prefixed` | 150.7871.10 | WebRTC; `jni/arm64-v8a/liblkjingle_peerconnection_so.so` + `libs/shadow-all.jar` с `livekit.org.webrtc.FrameCryptorKeyProvider` (нужен для E2EE) |
| `io.livekit:livekit-ffi-android` | 0.13.2 | `jni/arm64-v8a/liblivekit_ffi.so` |
| `com.github.davidliu:audioswitch` | 039a35aefab7747c557242fa216c9ea11743b604 | выбор аудиоустройства; **только JitPack** |
| `com.squareup.okhttp3:okhttp` | 4.12.0 | сигнализация |
| `javax.sip:android-jain-sip-ri`, `com.google.protobuf`, `com.google.dagger`, `com.vdurmont:semver4j`, `com.auth0.android:jwtdecode` | по POM | сигнализация/JSON |

`io.livekit:livekit-android-camerax` не добавлялся: камера управляется через
сам SDK (`setCameraEnabled`/`switchCamera`), CameraX-обёртка нужна только для
pinch-to-zoom/torch. E2EE (`io.livekit.android.e2ee.*`) входит в основной AAR —
отдельных зависимостей не требуется.

## 3. Изменения в сборке

`Android/app/build.gradle.kts`:

```kotlin
dependencies {
    // ...
    val liveKit = "2.32.0"
    implementation("io.livekit:livekit-android:$liveKit")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.10.2")
}
```

`Android/settings.gradle.kts` — JitPack на уровне settings:

```kotlin
dependencyResolutionManagement {
    repositories {
        maven("https://jitpack.io")
    }
}
```

Репозиторий добавлен на уровне settings, а не project: Skip-плагин сам
объявляет repositories в `dependencyResolutionManagement` и в сгенерированных
settings использует `RepositoriesMode.FAIL_ON_PROJECT_REPOS`, при котором
project-level repositories — ошибка сборки.

ABI и упаковка .so не менялись: `defaultConfig.ndk.abiFilters += "arm64-v8a"`,
`SKIP_EXPORT_ARCHS=aarch64` в CI, `packaging.jniLibs.useLegacyPackaging=true`,
`pickFirsts += "**/*.so"`.

Для E2EE **не нужны** новые Gradle-зависимости и нет отдельного AAR: классы
`E2EEOptions`/`BaseKeyProvider`/`KeyProviderKeySize` и WebRTC
`FrameCryptorKeyProvider` уже в существующих артефактах.

## 4. E2EE-ключ звонка: контракт Android ↔ iOS

Ключ — 32 сырых байта MLS-exporter'а (`nexus_export_call_key`, label
`nexus-call-key-v1`, docs/calls/E2EE.md). Сервер, LiveKit и push не видят ключ;
Kotlin получает его от Swift-слоя и не выводит сам.

Контракт (реализован в `LiveKitE2EE.kt`, проверен `E2EEContractTest`):

1. **Транспорт Swift → Kotlin**: Base64URL без padding (ASCII-строка проходит
   через `AnyDynamicObject`/Intent extras); Kotlin декодирует в сырые 32 байта
   и затирает декодированную копию. Пустой/битый/не-32-байтный ключ — отказ
   (`e2ee_key_missing`), Activity не открывается.
2. **Ключ внутри SDK**: Android кладёт **сырые байты** напрямую в WebRTC
   key provider: `BaseKeyProvider.rtcKeyProvider.setSharedKey(0, keyBytes)`
   (обходя строковую обёртку `setSharedKey(String)`, которая делает
   `toByteArray()` UTF-8). iOS-адаптер (`BaseKeyProvider.setKey(keyData:)`)
   кладёт те же сырые байты — материал совпадает байт в байт.
3. **Параметры frame cryptor** (`LiveKitE2EE.buildOptions`) явно равны
   iOS-дефолтам SDK 2.21.0 (прибит в ios/project.yml): salt
   `LKFrameEncryptionKey`, magic `LK-ROCKS`, keyRingSize 16, PBKDF2,
   failureTolerance -1, ratchetWindowSize 0 (в shared-key режиме авто-ratchet
   выключен), **AES-GCM 128 бит** (`KeyProviderKeySize.BITS_128`). Размер ключа
   менять только одновременно на обеих платформах: 128-битный и 256-битный
   участники не расшифруют друг друга.
4. **Подтверждение**: `isE2EEActive()`/событие `e2ee` появляются только после
   `RoomEvent.TrackE2EEStateEvent(E2EEState.OK)` от SDK. «Ключ передан» ≠
   «медиа шифруется». `MISSING_KEY`/`ENCRYPTION_FAILED`/`DECRYPTION_FAILED`/
   `INTERNAL_ERROR` — терминальны: звонок завершается (`ended(reason=e2ee)`),
   продолжения в plaintext нет.
5. **Жизнь ключа**: `LiveKitCallSession.finishSession()` затирает Config-копию,
   отпускает провайдер; `LiveKitE2EE.zeroize` — сразу после handoff. Ключ не
   логируется (`Config.toString()` тоже redacted; проверяется скриптом,
   раздел 7).
6. **Ротация ключа (смена MLS-эпохи/reconnect)**: `AndroidLiveKit.setE2EEKey`
   → `LiveKitBridge.setE2EEKey` → `LiveKitCallSession.setE2EEKey` ставит новый
   сырой ключ в живой frame cryptor (v1: key index 0, перезапись, без
   пересоздания Room). Отказ SDK = false → вызывающий flow обязан завершить
   звонок (fail closed). После успешной смены короткое окно
   `e2eeRotationGrace` не считает `DECRYPTION_FAILED` кадров старой эпохи
   терминальным; первое `E2EEState.OK` закрывает окно. Кто и когда зовёт
   ротацию (MLS commit/envelope handshake) — уровень общего call flow
   (раздел 10), в этом слое только реальный рычаг.

Осталось за рамками Android-слоя (см. раздел 10): доставка `CallKeyEnvelope`
поверх MLS-сообщения, `nexus_retire_call_key` на терминальном переходе и
проверка интеропа iPhone↔Android на реальном LiveKit (docs/calls/E2EE.md §8.3).

## 5. Разрешения и runtime-запрос

`Android/app/src/main/AndroidManifest.xml`:

- были: `INTERNET`, `RECORD_AUDIO`, `CAMERA` (+ `uses-feature` camera/microphone
  `required=false`);
- добавлены: `ACCESS_NETWORK_STATE`, `MODIFY_AUDIO_SETTINGS`,
  `FOREGROUND_SERVICE`, `FOREGROUND_SERVICE_MICROPHONE`,
  `FOREGROUND_SERVICE_CAMERA`, `POST_NOTIFICATIONS`;
- `BLUETOOTH_CONNECT` намеренно не запрашивается (BT-гарнитура — отдельный
  шаг; без него звонок идёт на динамике/наушниках телефона, а не падает).

Runtime-план (`LiveKitCallActivity.requestNeededPermissions()`):

1. `RECORD_AUDIO` — всегда (без него звонка нет);
2. `CAMERA` — только для видеозвонка;
3. `POST_NOTIFICATIONS` — на API 33+, **необязательное**;
4. при отказе в обязательных — событие `error` + `ended(reason=permission)`,
   экран закрывается, серверный звонок завершается Swift-стороной
   (`POST /v1/calls/{id}/end` уже есть в контракте);
5. после разрешений стартует `LiveKitCallService`
   (`foregroundServiceType="microphone|camera"`) и только затем
   `room.connect()`.

Android 14+ требует, чтобы FGS с типами microphone/camera был объявлен и
запущен из foreground — Activity это и делает; сервис владеет только
уведомлением/жизненным циклом процесса, медиа-сессией владеет Activity.

## 6. Файлы

Новые Kotlin-файлы (`Android/app/src/main/kotlin/`):

| Файл | Роль |
|---|---|
| `LiveKitE2EE.kt` | E2EE-ключ: Base64URL→32 байта, валидация call_id/ключа, `BaseKeyProvider` + raw `setSharedKey`, затирание, размер 128 бит; fail closed |
| `LiveKitBridge.kt` | Swift-facing статические методы (`AnyDynamicObject`), JSON-очередь событий, снимок состояния, fail-closed валидация `launchCall` |
| `LiveKitCallSession.kt` | `Room` с `RoomOptions(e2eeOptions=…)`, connect/publish, рендер видео, маршрут звука, E2EE-state, `RoomEvent` → события, lifecycle-sync |
| `LiveKitCallActivity.kt` | полноэкранный экран: SurfaceViewRenderer'ы, кнопки, разрешения, back, fail-closed валидация extras (включая adb-запуск), `onStart`-sync |
| `LiveKitCallService.kt` | foreground-сервис звонка + уведомление |

Изменены: `Main.kt` (`LiveKitBridge.attach` рядом с `MediaBridge.attach`),
`AndroidManifest.xml`, `Android/app/build.gradle.kts`,
`Android/settings.gradle.kts`, `Android/scripts/verify-livekit-apk.sh`.

Swift-часть (`Sources/NexusAndroid/`):

| Файл | Роль |
|---|---|
| `AndroidLiveKit.swift` | `AndroidLiveKit` + `AndroidLiveKitEvent`: `launchCall(url:token:callID:…:e2eeKeyBase64URL:)`, raw-key convenience `e2eeKey: Data?`, `launchCall(livekit:callID:kind:…)` из серверного `APICallLiveKit`, управление, `isE2EEActive()`, `audioRoute()`, события (JSON → struct) |
| `AndroidLiveKitCallClient.swift` | реализация общего `NXCallMediaClient` для одного звонка: `connect(url:token:videoEnabled:callID:e2eeKey:)` → настоящий Android-экран через `AndroidLiveKit.launchCall`, опрос событий → общий `NXCallMediaState`/`NXCallE2EEState`, `updateE2EEKey`/`rotateE2EEKey`, mute/camera/flip/disconnect; платформенные хуки `onCallEnded`/`onAudioRouteChanged`/`onAudioInterruption`; видео рисует Activity |
| `AndroidCallPlatform.swift` | сборка `NXCallPlatform`: mediaFactory (`AndroidLiveKitCallClient(callID:)`), `NXCallPlatformAudio` поверх Kotlin AudioSwitch (speaker/earpiece/BT, аудиофокус → прерывание), `NXCallPlatformNotifications` (системного экрана нет: report* → false; lifecycle → возврат из фона перепроверяет звонок по REST), haptics no-op |
| `AndroidCallCenter.swift` | `@Observable`-адаптер над `NXCallStateObserving` (Combine на Android нет): копия фазы/сессии/ошибки/таймера + действия (`accept`/`reject`/`hangup`/`toggleMute`/`toggleSpeaker`/`toggleCamera`/`flipCamera`) + WS-события `call.*` в общий сервис + история звонков |
| `AndroidCallScreen.swift` | единственная поверхность звонка: входящий (`Ответить`/`Отклонить`), исходящий/connecting, активный (mute/speaker/camera/flip/end), терминальная карточка; висит поверх RootView, пока сервис не вернётся в idle |
| `NexusAndroidApp.swift` | `AndroidCallAppWiring`: единственная точка `NXCallService.shared.attach(api:me:keyProvider:platform:)` с `NXCallKeyProviderAdapter(CryptoBridge)`; `AndroidCallCenter.bind/startRealtime` при входе, `detach` при выходе, foreground-hook из `onResume` |
| `Session.swift` | после входа отдаёт общему call flow API-клиент и MLS-ядро (`callCryptoBridge`), при выходе гасит звонок |
| `ChatView.swift` / `ProfileView.swift` | кнопки аудио/видеозвонка в шапке чата и «перезвонить» в истории звонков профиля — только через `NXCallService.shared.startCall` |

Событие (JSON-строка в очереди; Swift парсит в `AndroidLiveKitEvent`; поле
`callID` есть у всех событий сессии — Swift отбрасывает события чужого звонка):

| type | Поля | Когда |
|---|---|---|
| `state` | `state` = idle/connecting/connected/reconnecting/disconnected, `reason`, `message`, `callID` | смена состояния комнаты |
| `error` | `message`, `callID` | ошибка SDK/подключения/камеры/микрофона/E2EE |
| `e2ee` | `active`, `callID` | SDK подтвердил/потерял E2EE (`E2EEState.OK`/ошибка) |
| `microphone` | `enabled`, `callID` | микрофон включён/выключен |
| `camera` | `enabled`, `callID` | камера включена/выключена |
| `cameraSwitched` | `front`, `callID` | переключение фронт/тыл |
| `speaker` | `enabled`, `callID` | динамик/наушник (намерение кнопки) |
| `audioRoute` | `route` = speaker/earpiece/bluetooth/headphones, `callID` | фактический маршрут AudioSwitch: подключили/вынули гарнитуру, Bluetooth |
| `audioFocus` | `focused`, `callID` | системный аудиофокус потерян/возвращён (GSM-звонок, будильник) |
| `participants` | `remote`, `callID` | участник вошёл/вышел |
| `remoteVideo` | `active`, `participant`, `callID` | удалённое видео появилось/исчезло |
| `speaking` | `identities`, `callID` | активные говорящие |
| `ended` | `reason`, `message`, `callID` | звонок завершён (основание закрыть экран/сессию) |

`reason` у `ended`: `user` (кнопка/back), `remote` (endCall из Swift),
`activity_closed`, `permission`, `error`, `connect`, `bad_args`,
`e2ee_key_missing`, `e2ee` (SDK не подтвердил/потерял шифрование),
`client_initiated`/`room_deleted`/… (значения `RoomEvent.DisconnectReason` в
lowercase).

## 7. Проверки: что прогнано локально и что даёт CI

### 7.1 Локальная compile-проверка Kotlin-слоя (прогнана здесь)

Полный Skip/AGP-пайплайн в этой среде недоступен (Windows, нет Xcode/Skip,
Android SDK/Gradle в репозитории нет), но Kotlin-слой скомпилирован против
**реальных** артефактов:

- компилятор Kotlin 2.1.20 (`kotlin-compiler-embeddable`), `-no-stdlib`,
  `-jvm-target 17` (как в `Android/app/build.gradle.kts`);
- реальные Maven-артефакты: `livekit-android-2.32.0.aar` (`classes.jar`),
  `android-prefixed-150.7871.10.aar` (`libs/shadow-all.jar` — WebRTC-классы
  `livekit.org.webrtc.*`, включая `FrameCryptorKeyProvider`),
  `com.github.davidliu:audioswitch` (JitPack), `kotlinx-coroutines-core-jvm
  1.10.2`;
- `android.jar` (API 34; из локального Android SDK) и **не поставляемые в
  репозиторий** минимальные заглушки только для компиляции
  `androidx.appcompat.app.AppCompatActivity`, `androidx.activity.*`,
  `androidx.core.content.ContextCompat` (сигнатуры, не рантайм).

Команда (сокращённо):

```bash
java -cp "kotlin-compiler-embeddable.jar:kotlin-stdlib.jar:..." \
  org.jetbrains.kotlin.cli.jvm.K2JVMCompiler \
  -no-stdlib -jvm-target 17 \
  -classpath "livekit-classes.jar:webrtc-shadow-all.jar:audioswitch.jar:android.jar:coroutines.jar:stubs.jar" \
  -d out \
  Android/app/src/main/kotlin/LiveKitE2EE.kt \
  Android/app/src/main/kotlin/LiveKitBridge.kt \
  Android/app/src/main/kotlin/LiveKitCallSession.kt \
  Android/app/src/main/kotlin/LiveKitCallActivity.kt \
  Android/app/src/main/kotlin/LiveKitCallService.kt
```

Результат: **EXIT=0, 19 `.class`**. `javap` по байткоду подтверждает реальные
вызовы SDK, а не заглушки: `BaseKeyProvider.<init>(...PBKDF2,
KeyProviderKeySize.BITS_128)`, `FrameCryptorKeyProvider.setSharedKey(I,[B)`,
`E2EEOptions.<init>`, `RoomOptions.<init>(…, E2EEOptions, …)`,
`LiveKit.create(RoomOptions)`, `RoomEvent$TrackE2EEStateEvent`,
`RoomEvent.Reconnecting`, `Room.initVideoRenderer`.

### 7.2 JVM-тест E2EE-транспорта (прогнан здесь)

Скомпилированный `LiveKitE2EE` запущен на JVM с минимальной заменой
`android.util.Base64`/`Log`; проверено 15 утверждений: Base64URL без padding и
с padding, стандартный Base64 (+/), побайтовое равенство 32-байтного ключа,
отказ для пустой строки/не-base64/31/33 байт, границы call_id (0, обычный,
128, 129), затирание ключа `zeroize` (включая `null`-no-op). Итог:
`E2EE TRANSPORT CONTRACT: OK (15 checks)`.

### 7.3 Проверка исходников и APK (`Android/scripts/verify-livekit-apk.sh`)

Скрипт вызывается существующим шагом CI `Verify LiveKit media packaging`
(`.github/workflows/android-apk.yml`) и теперь проверяет:

- native: `liblkjingle_peerconnection_so.so`, `liblivekit_ffi.so`,
  `libnexus_crypto.so`; ABI только `arm64-v8a`;
- dex: `io/livekit/android/LiveKit` и **`io/livekit/android/e2ee/
  BaseKeyProvider`** (E2EE-классы реально упакованы — иначе fail closed
  недоказуем);
- manifest (при наличии aapt2): permissions и
  `LiveKitCallActivity` + `LiveKitCallService(foregroundServiceType)`;
- **исходный контракт** (ловит рассинхрон раньше устройства): Swift-фасад
  передаёт `callID`/`e2eeKeyBase64URL`/`isE2EEActive()`; адаптер зовёт
  `AndroidLiveKit.launchCall` и падает без ключа (`e2eeKeyMissing`);
  Kotlin-мост принимает ключ и кладёт `e2ee_key_missing` в `ended`; Activity
  валидирует `EXTRA_E2EE_KEY` (в т.ч. adb-путь); сессия создаёт Room только с
  `RoomOptions(e2eeOptions=…)`, наблюдает `TrackE2EEStateEvent`, отражает
  reconnect/remote video/lifecycle; `LiveKitE2EE` кладёт сырой ключ в
  `FrameCryptorKeyProvider`, использует `BITS_128` и затирает ключ; «plaintext
  fallback» (`LiveKit.create(ctx)` без E2EE) и логирование ключа — ошибка;
- **общий call flow** (task-17/task-18): `Package.swift` действительно компилирует
  `CallsCore/NXCallService.swift` для Android; адаптер объявляет
  `NXCallMediaClient`; платформа собирает `NXCallPlatform(`; завершение родного
  экрана уходит в `systemEnd(callID:)`; приложение делает
  `NXCallService.shared.attach(` с `NXCallKeyProviderAdapter`; чат-UI зовёт
  `NXCallService.shared.startCall`. Если общий таргет когда-нибудь уберут из
  `Package.swift`, скрипт печатает предупреждение вместо «тихого» дрейфа.


Скрипт прогнан локально на последнем CI-APK (build 7, commit `9558c8d`;
aapt2-часть пропущена — в этой среде нет Android build-tools): все native/dex/
wiring-проверки прошли, `LiveKit packaging: OK`. В последнем APK E2EE-классы
найдены в `classes4.dex` — значит проверка `BaseKeyProvider` пройдёт на
реальной сборке.

**Чего локальные проверки не доказывают:** сборку Skip (транспиляция Swift,
AGP 9/compileSdk 37.1, упаковка APK, JitPack-резолвинг в Gradle), компиляцию
изменённых Swift-файлов Android-таргета (Swift-тулчейна здесь нет) и работу
медиа/E2EE на устройствах. Это закрывает CI (раздел 8).

### 7.4 Проверки подключения общего call flow (task-18)

Полного Swift/Kotlin-тулчейна и Android SDK в этой среде нет, поэтому вместо
сборки прогнаны статические и контрактные проверки на реальных исходниках:

1. **QA-верификатор общего ядра и мобильной стыковки** (независимый скрипт QA):
   `node scripts/calls/verify-mobile-call-core.mjs` → `44 passed, 0 failed,
   1 info/skipped`, `STATIC RESULT: OK`. Android-часть проверяет именно эту
   задачу: адаптер объявляет `NXCallMediaClient`, `connect` принимает
   `callID:` + `e2eeKey:`, зовёт `AndroidLiveKit.launchCall(callID:e2eeKey:)`,
   fail-closed без ключа, нет второй state machine, UI зовёт
   `NXCallService.shared.startCall`, приложение делает `attach(... platform:
   keyProvider:)` с `NXCallKeyProviderAdapter`, есть входящий/активный экран.
2. **Скрипт CI-проверки LiveKit-контракта** прогнан на последнем реальном APK
   (build 7): native/dex-части APK и весь блок `wiring:` по исходникам прошли,
   `LiveKit packaging: OK` (aapt2-часть пропущена — build-tools в среде нет).
3. **Синтаксический разбор** изменённых Swift/Kotlin-файлов (tree-sitter
   грамматики, не type-check): 42 Swift-файла `Sources/NexusAndroid/**` +
   `ios/Nexus/CallsCore/**` и 12 Kotlin-файлов — 0 ошибок синтаксиса.
4. **Сверка контрактов**: члены `NXCallMediaClient`/`NXCallPlatformAudio`/
   `NXCallPlatformNotifications` и вызываемые `NXCallService.*`/`AndroidLiveKit.*`
   методы сверены с объявлениями в `ios/Nexus/CallsCore/**` и
   `Sources/NexusAndroid/**` (все обязательные реализации присутствуют;
   `beginRingingBackgroundTask`/`endRingingBackgroundTask` — default-реализации
   протокола).

Что закрывает только CI/устройство: тип-чек Swift-компиляции, Kotlin/AGP-сборку,
реальный invoke `AnyDynamicObject`-моста, WS-доставку `call.invite` на Android
runtime (URLSessionWebSocketTask в Swift SDK для Android) и медиа/E2EE на двух
устройствах.

## 8. Что должен показать CI (точный ожидаемый результат)

`android-apk` запускается на macOS-раннере (Xcode + Skip + Android SDK) и
собирает APK. Workflow триггерится:
- push в ветку `android/skip-fuse`;
- `workflow_dispatch` — **на текущей ветке `release-alpha` нужен ручной
  запуск**: `gh workflow run android-apk.yml --ref release-alpha` (или
  `workflow_dispatch` из UI с этой веткой).

Ожидаемый результат (build gate):

1. `Assemble APK` — успех. Риски, которые ловит именно CI: JitPack-резолвинг
   `audioswitch` (если Skip задаёт `RepositoriesMode` иначе — см. §3),
   Kotlin-метаданные `kotlinx-coroutines-android:1.10.2`, компиляция
   `Sources/NexusAndroid/*.swift` для Android-триплета (адаптер
   `AndroidLiveKitCallClient.swift`, платформа `AndroidCallPlatform.swift`,
   UI-адаптер `AndroidCallCenter.swift`, экран `AndroidCallScreen.swift`,
   wiring `NexusAndroidApp.swift`/`Session.swift`, кнопки в `ChatView`/
   `ProfileView`) и Kotlin-сборка изменённых `LiveKitBridge.kt`/
   `LiveKitCallSession.kt`.

2. `Verify LiveKit media packaging` — успех, а в логе — строки
   `ok dex: io/livekit/android/e2ee/BaseKeyProvider`, `ok wiring: …` и
   `LiveKit packaging: OK`.
3. Артефакт `nexus-android-apk` содержит новый APK; увеличивать версию/build
   не нужно для проверки, но перед релизом — `Skip.env`.
4. Если упадёт Kotlin-компиляция Gradle — почти наверняка из-за
   `kotlinx-coroutines-android` версии для Kotlin-версии Skip; лечение —
   взять версию из `skip.yml` фреймворков Skip или 1.9.0.

После успеха CI остаётся только device-тест (раздел 11).

## 9. Отладка без Swift

Экран можно открыть с настоящими url/token/callID/e2ee-ключом (например, из
ответа `POST /v1/calls/{id}/accept`; ключ — Base64URL 32 байт MLS-ключа),
чтобы проверить медиа независимо от SwiftUI. Без `nexus.livekit.callID` и
`nexus.livekit.e2eeKey` экран сразу завершится с `e2ee_key_missing`/`bad_args`:

```bash
adb shell am start -n com.nexus.messenger.android/nexus.android.LiveKitCallActivity \
  -e nexus.livekit.url 'wss://nexus.valhalla.zoomix-one.ru/livekit' \
  -e nexus.livekit.token '<jwt>' \
  -e nexus.livekit.callID '<call_id>' \
  -e nexus.livekit.e2eeKey '<base64url_32_bytes>' \
  --ez nexus.livekit.video true \
  --ez nexus.livekit.microphone true \
  --ez nexus.livekit.camera true \
  -e nexus.livekit.displayName 'Тест'
```

`call_id` — серверный ULID звонка; `e2eeKey` — Base64URL без padding
32-байтного ключа из MLS-exporter'а (`nexus_export_call_key`). Ключ не
логируется и не сохраняется.

Логи: `adb logcat -s NexusLiveKitBridge NexusLiveKitSession NexusLiveKitE2EE
NexusLiveKitService`.

## 10. Общий call flow подключён на Android (task-17/task-18)

Раньше `NXCallService` жил только в iOS-модуле, и Android держал собственный
адаптер «на будущее». Теперь общий слой — отдельный SwiftPM-таргет
`NexusCallCore` (`Package.swift`), `NexusAndroid` зависит от него, а
`CallsClient.swift` лежит в общем `NexusCore`. Android больше не изобретает
вторую state machine:

1. `AndroidLiveKitCallClient` реализует общий `NXCallMediaClient`
   (`connect(url:token:videoEnabled:callID:e2eeKey:)`, `updateE2EEKey`,
   mute/camera/flip/disconnect). Фаза/таймеры/сервер — у `NXCallService`.
2. `NXCallService.shared.attach(api:me:keyProvider:platform:)` вызывается один
   раз из `NexusAndroidApp.swift` → `AndroidCallAppWiring.sessionDidSignIn`
   после входа: `NXCallKeyProviderAdapter(CryptoBridge)` даёт MLS-ключ звонка,
   `AndroidCallPlatform` — mediaFactory/audio/notifications.
3. UI — только методы сервиса: кнопки аудио/видеозвонка в `ChatView`,
   входящий/активный `NXCallScreen` поверх `RootView`, «перезвонить» в истории
   звонков `ProfileView`.
4. Терминальные переходы: `retireCallKey` делает общий сервис; живой
   Android-экран, закрытый кнопкой/back, присылает `onCallEnded` →
   `systemEnd(callID:)` → end/reject на сервере.
5. Аудио/lifecycle: фактический маршрут (speaker/earpiece/Bluetooth/наушники)
   и системный аудиофокус приходят из Kotlin (`audioRoute`/`audioFocus`),
   возврат из фона (`NexusAndroidAppDelegate.onResume`) перепроверяет звонок по
   REST, а входящий звонок приходит WS-событием `call.invite` (общий
   `RealtimeClient` из `NexusCore`, разбор — в `AndroidCallCenter`).

Что по-прежнему не проверено локально и остаётся вне этой задачи:

* **сборка APK** (`android-apk` CI) — Swift-тулчейна/Skip/Android SDK в этой
  среде нет, поэтому Swift-компиляция новых файлов — CI-гейт;
* **входящий звонок в фоне**: нужен FCM-получатель (серверный push-пакет есть,
  Android-клиента нет); пока процесс жив, звонок приходит по WS и показывается
  внутри приложения. Системного экрана входящего звонка (аналог CallKit) на
  Android нет — по контракту `NXCallPlatformNotifications.reportIncoming`
  возвращает false, и звонок идёт в приложении;
* **E2EE-handshake-конверт**: роутинг `NXCallEnvelope` в `ios/Nexus/Core/
  MLSChat.swift` — задача общего слоя (README CallsCore «MLSChat»), Android её
  не решает;
* **device-тест iPhone↔Android**: одинаковый MLS-ключ/эпоха, аудио/видео в обе
  стороны, wrong-key negative, reconnect, hangup.

## 11. Что осталось для реального аудио/видео

1. **CI-сборка APK** (раздел 8) — единственное, что доказывает Skip/Gradle/
   Swift/Kotlin-компиляцию новых файлов (локальный тип-чек в этой среде
   невозможен, см. §7.4).
2. **iOS-совместимость E2EE**: iOS-адаптер должен использовать тот же размер
   ключа (128 бит) и сырые байты; сейчас Android приведён к дефолту
   iOS-адаптера 2.21.0. Проверить на двух устройствах, что кадры расшифровываются
   (docs/calls/E2EE.md §7.2/§8.3).
3. **Серверный контракт**: `POST /v1/calls/{id}/accept`/`create` должен
   отдавать `livekit.url` + `livekit.token`; ключ сервер не отдаёт (и не
   должен — он выводится из MLS). Без токена звонок честно не начнётся.
4. **Входящий звонок в фоне (FCM)**: нужен Android-получатель push и
   foreground/notification-поверхность входящего звонка. Сейчас входящий
   приходит WS-событием, пока процесс жив (`AndroidCallCenter.startRealtime`),
   и показывается `NXCallScreen` внутри приложения; `reportIncoming` в
   `NXCallPlatformNotifications` честно возвращает false.
5. **MLS-handshake-конверт**: роутинг `NXCallEnvelope` из `MLSChat.swift` —
   общий слой (README CallsCore «MLSChat»); на Android это тот же
   `NexusCore.MLSChat`, отдельного кода в `Sources/NexusAndroid` не нужно.
6. **Ротация E2EE-ключа**: `AndroidLiveKitCallClient.updateE2EEKey` реализован
   (Kotlin `setE2EEKey` ставит новый ключ в тот же frame cryptor), но общий
   `NXCallService` пока не зовёт его при смене MLS-эпохи — это задача
   lifecycle-слоя общего ядра.
7. **Проверка на устройствах:** два телефона, реальный LiveKit SFU: звук в обе
   стороны, echo/AEC, видео, переключение камеры, динамик/маршрут
   (Bluetooth/наушники), фон/блокировка экрана (FGS), потеря
   сети/reconnect, E2EE (frame cryptor state), входящий звонок по WS.
   В этой среде нет устройства и инструментов сборки.
8. **Осознанно не сделано:** CallKit-аналог (ConnectionService/self-managed),
   BT-кнопки гарнитуры (`BLUETOOTH_CONNECT`), screen share, group calls,
   вибро-хаптика звонка (haptics — no-op). E2EE **сделан** на уровне
   ключа/frame cryptor; MLS-envelope и retire — в общем слое.

