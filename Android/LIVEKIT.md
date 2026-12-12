# LiveKit на Android (Skip Fuse)

Состояние задачи task-10: платформенный слой звонков для Android. Документ
описывает выбранную архитектуру, точную версию SDK, изменения в сборке, что
доказуемо, что осталось и как проверить APK в CI.

**Коротко: полная Android-сборка (Skip Fuse → Gradle → APK) здесь не
проверена.** На машине разработки нет Xcode/Skip (Skip Fuse собирает Android
только с macOS + Swift Android SDK) и нет JDK/Gradle/Android SDK. Зато
Kotlin-слой (весь код работы с LiveKit) **скомпилирован локально вручную**
против реального `io.livekit:livekit-android:2.32.0`, WebRTC/audioswitch и
`android.jar` (API 36) компилятором Kotlin 2.1.20 — см. раздел 6. CI
`android-apk` остаётся build gate для всего Skip-пайплайна и APK. Ниже —
точные проверки артефакта и известные risk points.

## 1. Архитектура: почему именно так

В Skip Fuse (наш модуль `NexusAndroid`, `mode: 'native'`) есть три поддержанных
способа дотянуться до Kotlin (см. https://skip.dev/docs/modes/#bridging):

| Способ | Направление | Что требует | Годится ли |
|---|---|---|---|
| `@bridge` / `bridging: true` | Swift API → Kotlin | Пометить Swift-типы, собрать Kotlin-обёртки; вызовы идут из Kotlin в Swift | нет: нам нужен обратный вызов |
| Транспилируемый (Lite) модуль с `bridging: true` и `#if SKIP` Kotlin-вызовами | Swift API ↔ Kotlin | Отдельный `mode: 'transpiled'` модуль в `Package.swift`; Swift из Fuse-модуля видит его через бридж | да, но это новый модуль + правки корневого `Package.swift` (вне скоупа задачи) |
| `AnyDynamicObject` (SkipFuse) | Swift → любые Kotlin/Java статики и объекты | Ноль конфигурации; вызовы не проверяются компилятором | **выбран**: так уже работает `MediaBridge`/`AndroidBridge.swift` |

Выбран третий вариант: он минимален, не переводит приложение в Skip Lite, не
добавляет локальный HTTP-сервер и не трогает `Package.swift`. Официальный
кросс-платформенный модуль `skip-livekit` (https://skip.dev/docs/modules/skip-livekit/)
— это как раз Lite-модуль с `bridging: true`; он тоже вариант, но требует
правок корневого `Package.swift` и замены нашего UI-контракта на его API
(`LiveKitRoomManager`). Оставлен как рекомендация на будущее (раздел 7).

Итоговая схема Android-звонка:

```
SwiftUI (Fuse, нативный Swift)          Kotlin / Android
────────────────────────────            ─────────────────────────────────
APICallLiveKit {url, token}  ─────────► AndroidLiveKit.launchCall(...)
                                     └► LiveKitBridge (object, @JvmStatic)
                                          └► Intent → LiveKitCallActivity
                                               ├─ разрешения в рантайме
                                               ├─ LiveKitCallService (FGS)
                                               └─ LiveKitCallSession
                                                    ├─ LiveKit.create(ctx) → Room
                                                    ├─ room.connect(url, token)
                                                    ├─ localParticipant.setMicrophoneEnabled
                                                    ├─ localParticipant.setCameraEnabled
                                                    ├─ SurfaceViewRenderer удалённого+локального видео
                                                    ├─ audioSwitchHandler (динамик/наушник)
                                                    └─ RoomEvent'ы → JSON-очередь
Swift опрашивает           ◄──────────── LiveKitBridge.takeEvents()
AndroidLiveKit.drainEvents()/pollEvents()
```

Почему Activity, а не SwiftUI-экран: SwiftUI в Fuse рендерится нативно и не
умеет вставлять `android.view.View`, поэтому `SurfaceViewRenderer` (удалённое
и локальное видео) может жить только в обычной Android-иерархии View. Это тот
же компромисс, что у кружков (`VideoNoteRecordActivity`): Swift запускает
экран Intent'ом, а результат/состояние забирает опросом. Колбэки в обратную
сторону через `AnyDynamicObject` не передаются — поэтому события копятся в
синхронизированной JSON-очереди и забираются `takeEvents()`.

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
| `io.github.webrtc-sdk:android-prefixed` | 150.7871.10 | WebRTC; `jni/arm64-v8a/liblkjingle_peerconnection_so.so` (12 331 984 байт) |
| `io.livekit:livekit-ffi-android` | 0.13.2 | `jni/arm64-v8a/liblivekit_ffi.so` (1 593 576 байт) |
| `com.github.davidliu:audioswitch` | 039a35aefab7747c557242fa216c9ea11743b604 | выбор аудиоустройства; **только JitPack** |
| `com.squareup.okhttp3:okhttp` | 4.12.0 | сигнализация |
| `javax.sip:android-jain-sip-ri`, `com.google.protobuf`, `com.google.dagger`, `com.vdurmont:semver4j`, `com.auth0.android:jwtdecode` | по POM | сигнализация/JSON |

`io.livekit:livekit-android-camerax` не добавлялся: камера управляется через
сам SDK (`setCameraEnabled`/`switchCamera`), CameraX-обёртка нужна только для
pinch-to-zoom/torch.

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

`kotlinx-coroutines-android` объявлен явно, потому что в Gradle-метаданных
LiveKit корутины лежат в runtime-варианте и не попадают в compile classpath
потребителя, а наши Kotlin-файлы используют `CoroutineScope`/`launch`.

`Android/settings.gradle.kts` — JitPack:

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
project-level repositories — ошибка сборки. Остальные зависимости — Maven
Central, ничего дополнительно не нужно.

ABI и упаковка .so не менялись: `defaultConfig.ndk.abiFilters += "arm64-v8a"`,
`SKIP_EXPORT_ARCHS=aarch64` в CI, `packaging.jniLibs.useLegacyPackaging=true`,
`pickFirsts += "**/*.so"` (последнее заодно страхует от дублей
`libc++_shared.so`, если они появятся).

## 4. Разрешения и runtime-запрос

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
3. `POST_NOTIFICATIONS` — на API 33+, **необязательное**: отказ не блокирует
   звонок, просто foreground-уведомление не показывается;
4. при отказе в обязательных — событие `error` + `ended(reason=permission)`,
   экран закрывается, серверный звонок завершается Swift-стороной
   (`POST /v1/calls/{id}/end` уже есть в контракте);
5. после разрешений стартует `LiveKitCallService`
   (`foregroundServiceType="microphone|camera"`) и только затем
   `room.connect()`.

Android 14+ требует, чтобы FGS с типами microphone/camera был объявлен и
запущен из foreground — Activity это и делает; сервис владеет только
уведомлением/жизненным циклом процесса, медиа-сессией владеет Activity.

## 5. Файлы

Новые Kotlin-файлы (`Android/app/src/main/kotlin/`):

| Файл | Роль |
|---|---|
| `LiveKitBridge.kt` | Swift-facing статические методы (`AnyDynamicObject`), JSON-очередь событий, снимок состояния |
| `LiveKitCallSession.kt` | `Room`, connect/publish, рендер видео, маршрут звука, маппинг `RoomEvent` → события |
| `LiveKitCallActivity.kt` | полноэкранный экран: SurfaceViewRenderer'ы, кнопки, разрешения, back |
| `LiveKitCallService.kt` | foreground-сервис звонка + уведомление |

Изменены: `Main.kt` (`LiveKitBridge.attach(this)` рядом с `MediaBridge.attach`),
`AndroidManifest.xml`, `Android/app/build.gradle.kts`,
`Android/settings.gradle.kts`.

Swift-фасад: `Sources/NexusAndroid/AndroidLiveKit.swift` — `AndroidLiveKit` +
`AndroidLiveKitEvent` по образцу `AndroidBridge.swift`:
`isAvailable()`, `sdkVersion()`, `launchCall(url:token:video:microphone:camera:displayName:)`,
`endCall()`, `setMicrophoneEnabled`, `setCameraEnabled`, `switchCamera`,
`setSpeakerEnabled`, `is*Enabled`, `roomState()`, `isCallActive()`,
`remoteParticipants()`, `drainEvents()`, `pollEvents(seconds:handler:)`.

Событие (JSON-строка в очереди, Swift парсит в `AndroidLiveKitEvent`):

| type | Поля | Когда |
|---|---|---|
| `state` | `state` = idle/connecting/connected/reconnecting/disconnected, `reason`, `message` | смена состояния комнаты |
| `error` | `message` | ошибка SDK/подключения/камеры/микрофона |
| `microphone` | `enabled` | микрофон включён/выключен |
| `camera` | `enabled` | камера включена/выключена |
| `cameraSwitched` | `front` | переключение фронт/тыл |
| `speaker` | `enabled` | динамик/наушник |
| `participants` | `remote` | участник вошёл/вышел |
| `remoteVideo` | `active`, `participant` | удалённое видео появилось/исчезло |
| `speaking` | `identities` | активные говорящие |
| `ended` | `reason`, `message` | звонок завершён (основание закрыть SwiftUI-экран) |

`reason` у `ended`: `user` (кнопка/back), `remote` (endCall из Swift),
`activity_closed`, `permission`, `error`, `connect`, `bad_args`,
`client_initiated`/`room_deleted`/... (значения `RoomEvent.DisconnectReason` в
lowercase).

## 6. Локальная compile-проверка Kotlin-слоя

Полный Skip/AGP-пайплайн в этой среде недоступен (Windows, нет Xcode/Skip,
JDK/Gradle/Android SDK), но Kotlin-часть скомпилирована вручную — это
проверяет главный риск: соответствие кода реальному API LiveKit SDK.

Что использовалось:

- компилятор Kotlin 2.1.20 (`kotlin-compiler-embeddable`), `-no-stdlib`,
  `-jvm-target 17` (как в `Android/app/build.gradle.kts`, jvm из каталога Skip);
- реальные артефакты Maven: `livekit-android-2.32.0.aar` (classes.jar),
  `android-prefixed-150.7871.10.aar` (`libs/shadow-all.jar` — WebRTC-классы
  `livekit.org.webrtc.*`), `livekit-ffi-android-0.13.2.aar`,
  `com.github.davidliu:audioswitch` (JitPack);
- `android.jar` из Google Android Platform 36;
- `kotlinx-coroutines-core-jvm:1.10.2`, `kotlin-stdlib:2.1.20`;
- минимальные **не поставляемые в репозиторий** заглушки
  `androidx.appcompat.app.AppCompatActivity`, `androidx.activity.*`,
  `androidx.core.content.ContextCompat` (только сигнатуры, чтобы проверить
  Kotlin-код Activity/Service без скачивания всего AndroidX);

Команда (сокращённо):

```bash
java -cp "kotlin-compiler-embeddable.jar:kotlin-stdlib.jar:kotlin-reflect.jar:coroutines-core-jvm.jar:..." \
  org.jetbrains.kotlin.cli.jvm.K2JVMCompiler \
  -no-stdlib -jvm-target 17 \
  -classpath "livekit-classes.jar:webrtc-shadow-all.jar:ffi.jar:audioswitch.jar:android.jar:coroutines.jar:kotlin-stdlib.jar" \
  -d out \
  Android/app/src/main/kotlin/LiveKitBridge.kt \
  Android/app/src/main/kotlin/LiveKitCallSession.kt \
  Android/app/src/main/kotlin/LiveKitCallActivity.kt \
  Android/app/src/main/kotlin/LiveKitCallService.kt \
  <androidx-заглушки>
```

Результат: `EXIT=0`, 26 `.class`-файлов. То есть использование
`LiveKit.create`, `Room.connect/disconnect/release`, `Room.events`,
`SurfaceViewRenderer`/`initVideoRenderer`, `setMicrophoneEnabled`/
`setCameraEnabled`/`switchCamera`, `CameraPosition`, `audioSwitchHandler`/
`preferredDeviceList`/`selectDevice`, `RoomEvent.*`, а также Android API
(`Notification.Builder`, `ServiceInfo.FOREGROUND_SERVICE_TYPE_*`,
`startForeground(id, n, type)`, `POST_NOTIFICATIONS`, `ContextCompat`) —
компилируется против прибитых версий. **Чего это не доказывает:** сборку Skip
(транспиляция Swift, AGP 9/compileSdk 37.1, упаковка APK, JitPack-резолвинг в
Gradle) и совместимость с реальными AndroidX AAR — это проверяет CI.

## 7. Проверка APK (CI — build gate)

Скрипт: `Android/scripts/verify-livekit-apk.sh <apk>` (новый, можно вызвать из
workflow после `Verify APK`). Он проверяет:

- `lib/arm64-v8a/liblkjingle_peerconnection_so.so` — WebRTC (LiveKit SDK);
- `lib/arm64-v8a/liblivekit_ffi.so` — LiveKit FFI;
- `lib/arm64-v8a/libnexus_crypto.so` — существующий Rust MLS, не потерян;
- в dex есть дескрипторы `io/livekit/android/LiveKit` и
  `io/livekit/android/room/Room`;
- `aapt2 dump permissions` содержит `RECORD_AUDIO`, `CAMERA`,
  `FOREGROUND_SERVICE_MICROPHONE`, `FOREGROUND_SERVICE_CAMERA`,
  `POST_NOTIFICATIONS`;
- в APK нет других ABI-каталогов (только `arm64-v8a`);
- `aapt2 dump xmltree` содержит `LiveKitCallActivity` и
  `LiveKitCallService` с `foregroundServiceType`.

Пример шага workflow (`.github/workflows/android-apk.yml`, вне скоупа правки —
добавить владельцу CI):

```yaml
      - name: Verify LiveKit packaging
        run: bash Android/scripts/verify-livekit-apk.sh "$APK_PATH"
```

Ожидаемый прирост размера: WebRTC arm64 ~12.3 МБ несжатого `.so` (+1.6 МБ
livekit_ffi), в сжатом APK — оценочно +8–12 МБ; это нормально для WebRTC.

## 8. Что осталось для реального аудио/видео

1. **CI-сборка и фиксы интеграции.** Kotlin-API-часть уже проверена локальной
   компиляцией (раздел 6), поэтому риск сузился до Skip/Gradle-интеграции:
   прогнать `android-apk` на ветке с этими изменениями. Ожидаемые risk points
   (в порядке вероятности):
   - JitPack-репозиторий: если Skip-плагин задаёт `RepositoriesMode` иначе, чем
     ожидается, `audioswitch` не найдётся. Лечение: перенести
     `dependencyResolutionManagement`-блок в правильное место (см. раздел 3)
     либо заменить версию SDK на 2.24.0 (её использует `skip-livekit`, т.е.
     проверена в Skip-сборках).
   - `setCameraEnabled`/`setMicrophoneEnabled`/`switchCamera`/`RoomEvent` —
     сигнатуры сверены по sources-jar 2.32.0, но компилятор может найти
     нюансы (internal-типы, overload resolution). Код изолирован в
     `LiveKitCallSession.kt`.
   - версия `kotlinx-coroutines-android:1.10.2` должна читаться Kotlin-версией
     Skip; если CI упадёт на metadata — взять версию из `skip.yml` фреймворков
     Skip (`kotlin-coroutines`) или 1.9.0.
2. **Swift-интеграция экрана звонка.** На Android ещё нет call UI
   (`Sources/NexusAndroid`): добавить экран, который берёт `livekit.url/token`
   из `APICallLiveKit` и вызывает `AndroidLiveKit.launchCall(...)`, а
   `pollEvents` мапит события в `NXCallService`/`NXLiveKitCallClient`-подобный
   контракт. Для входящих — открывать экран после accept (+push-уведомление).
3. **Серверный контракт.** `POST /v1/calls/{id}/accept` должен отдавать
   `livekit.url` + `livekit.token`; сейчас на сервере может быть
   `503 livekit_unavailable` (медиаплан задеплоен отдельно). Без токена звонок
   честно не начнётся.
4. **Проверка на устройствах.** Два телефона, реальный LiveKit SFU: звук в обе
   стороны, echo/AEC, видео, переключение камеры, динамик, фон/блокировка
   экрана (FGS), потеря сети/reconnect. Этого нельзя сделать в текущей среде:
   нет устройства и SkIP/Swift-toolchain для сборки APK.
5. **Осознанно не сделано:** E2EE (сервер не выдаёт ключи, LiveKit insertable
   streams не настроен), CallKit-аналог (ConnectionService/self-managed), BT-
   гарнитура (`BLUETOOTH_CONNECT`), screen share, group calls.
6. **Альтернатива на будущее:** официальный `skip-livekit` (Lite-модуль,
   `bridging: true`, Android deps: `io.livekit:livekit-android:2.24.0` +
   `livekit-android-camerax`, JitPack). Подключение требует правок
   `Package.swift` (`.package(url: "https://source.skip.tools/skip-livekit.git", ...)`
   и `.product(name: "SkipLiveKit", ...)` в target `NexusAndroid`) и перевода
   экрана звонка на `LiveKitRoomManager`/`LiveKitRoomView`. Это следующий
   шаг, если хочется меньше своего Kotlin-кода, но больше зависимости от
   стороннего Lite-модуля.

## 9. Отладка без Swift

Экран можно открыть с настоящими url/token (например, из ответа
`POST /v1/calls/{id}/accept`), чтобы проверить медиа независимо от SwiftUI:

```bash
adb shell am start -n com.nexus.messenger.android/nexus.android.LiveKitCallActivity \
  -e nexus.livekit.url 'wss://nexus.valhalla.zoomix-one.ru/livekit' \
  -e nexus.livekit.token '<jwt>' \
  --ez nexus.livekit.video true \
  --ez nexus.livekit.microphone true \
  --ez nexus.livekit.camera true \
  -e nexus.livekit.displayName 'Тест'
```

Логи: `adb logcat -s NexusLiveKitBridge NexusLiveKitSession NexusLiveKitService`.
