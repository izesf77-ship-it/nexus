# iOS builds: identity, versioning, artifacts

Как устроена сборка iOS-приложения и почему две разные сборки больше не могут
«слиться» в одну установку.

---

## 1. Идентичность сборки

iOS считает приложением то, у чего совпадает `CFBundleIdentifier`. Пока все
сборки шли под одним идентификатором, установка новой версии поверх старой
выглядела как «предложение переподписать приложение», а на экране оставался
старый дизайн: система обновляла бандл, но пользователь не мог отличить, что
именно установлено.

| Канал | Bundle ID | Имя на домашнем экране | Когда используется |
|---|---|---|---|
| `dev` | `com.nexus.messenger.dev` | NEXUS Dev | push в `stage4-5` / `main`, ручной запуск |
| `preview` | `com.nexus.messenger.preview` | NEXUS Preview | pull request |
| `production` | `com.nexus.messenger` | NEXUS | тег `ios-v*` |

Три идентификатора можно держать на одном телефоне одновременно: они не
перетирают друг друга и видны как разные приложения.

## 2. Версия и номер сборки

* `CFBundleShortVersionString` — маркетинговая версия из [`ios/VERSION`](../ios/VERSION)
  (`0.1.0-alpha.1`). Меняется руками, когда меняется продукт.
* `CFBundleVersion` — номер сборки, `run_number * 100 + run_attempt`.
  Умножение нужно потому, что GitHub переиспользует `run_number` при
  перезапуске прогона: без него повторный запуск дал бы тот же номер, и iOS
  отказалась бы считать бандл новым.
* `NexusCommitSHA`, `NexusCommitShort`, `NexusBuildDate`, `NexusBuildChannel`,
  `NexusBuildConfiguration`, `NexusUIFingerprint` — попадают в `Info.plist` и
  показываются на экране «Настройки → О приложении».

Ничего из этого не задаётся руками в Xcode: всё пишет
[`ios/scripts/generate-build-config.sh`](../ios/scripts/generate-build-config.sh)
в `ios/Generated/` (папка в `.gitignore` — устаревший штамп не может попасть в
коммит).

## 3. Конвейер сборки

`.github/workflows/ios-unsigned-ipa.yml`, раннер `xcode-27`:

1. `actions/checkout` с полной историей, затем проверка: `HEAD == github.sha`
   и `git status --porcelain` пуст. Грязное дерево — падение, а не сборка.
2. `rm -rf build ios/Generated ios/Nexus.xcodeproj ios/build` и удаление
   старых `.ipa`.
3. `cargo clean -p nexus-crypto`, пересборка `libnexus_crypto.a` под
   `aarch64-apple-ios` и `aarch64-apple-ios-sim`, сборка XCFramework с нуля.
4. Генерация `BuildConfig.xcconfig`, `BuildStamp.swift`, `build-info.env`.
5. `xcodegen generate` — проект создаётся заново, а не берётся из прошлого
   прогона.
6. `xcodebuild test` в симуляторе: приложение запускается и проходят
   unit-тесты (это и есть smoke test).
7. `xcodebuild clean build` под устройство, без подписи.
8. Упаковка IPA с уникальным именем.
9. `verify-ipa.sh` — проверки ниже.
10. Манифест, SHA256, отчёт в `$GITHUB_STEP_SUMMARY`, загрузка артефакта.

## 4. Что проверяет `verify-ipa.sh`

| Проверка | Как | Что ловит |
|---|---|---|
| Bundle ID | `Info.plist` vs `build-info.env` | сборку не того канала |
| Версия | `CFBundleShortVersionString` | расхождение с `ios/VERSION` |
| Номер сборки | `CFBundleVersion` | повторный/старый номер |
| Имя приложения | `CFBundleDisplayName` | установку «не того» NEXUS |
| Исполняемый файл | `CFBundleExecutable` существует и исполняем | битый бандл |
| Архитектура | `lipo -archs` (на Linux — `file`) | сборку не под arm64 |
| Происхождение | литерал `nexus-build-stamp:<sha>:<build>:<ui>` в Mach-O | старый код, старый DerivedData, чужой IPA |
| UI-исходники | `NexusUIFingerprint` = SHA-256 всех Swift-файлов и `project.yml` | «собралось, но UI старый» |
| Подпись | нет `_CodeSignature`, `embedded.mobileprovision` | случайно подписанный бандл |
| Размер | > 1 МБ | пустой Payload |
| SHA256 | `shasum -a 256` | целостность артефакта |

Ключевая проверка — штамп в бинарнике. `BuildStamp.swift` генерируется из
того же `build-info.env`, что и `Info.plist`, а `marker` — одна литеральная
строка, поэтому `grep -a` находит её в `__TEXT,__cstring`. Если Xcode собрал
приложение из старого `DerivedData` или из другого checkout, штамп не совпадёт
с ожидаемым и сборка упадёт до публикации.

`NexusUIFingerprint` считается по содержимому `ios/Nexus/**/*.swift`,
`*.h` и `ios/project.yml`. Любое изменение UI меняет отпечаток, и старый
бинарник перестаёт проходить проверку.

## 5. Артефакты

Имя артефакта и IPA: `nexus-<channel>-<version>-build-<build>-<sha7>`.

```
nexus-dev-0.1.0-alpha.1-build-12501-1f9544d.ipa
nexus-dev-0.1.0-alpha.1-build-12501-1f9544d-manifest.json
nexus-dev-0.1.0-alpha.1-build-12501-1f9544d.sha256
test.log
build.log
```

`actions/upload-artifact@v4` не перезаписывает артефакт с существующим именем,
а имя содержит номер сборки и коммит, поэтому опубликовать старый IPA под
новым именем нельзя.

Манифест (`-manifest.json`) содержит канал, версию, номер сборки, bundle id,
полный и короткий SHA, отпечаток UI, имя и SHA256 файла, размер, архитектуру,
минимальную ОС, данные прогона и версии инструментов.

## 6. Локальная сборка

```bash
make ios-config                 # ios/Generated/* из ios/VERSION и HEAD
cd ios && xcodegen generate
xcodebuild -project Nexus.xcodeproj -scheme Nexus -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath ../build/DerivedData \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
```

Для другой идентичности:

```bash
./ios/scripts/generate-build-config.sh --channel preview --build 200
```

### Куда смотрит сборка

Адрес бэкенда компилируется в `BuildStamp.apiURL`, а не лежит в `Info.plist`:
так тестовую сборку можно направить на локальный сервер, не редактируя
`project.yml`. В `xcconfig` его положить нельзя — `//` там начинает комментарий.

```bash
./ios/scripts/generate-build-config.sh --channel dev --build 200 \
  --api-url http://192.168.1.10:8080
```

В GitHub Actions то же поле — `api_url` у `workflow_dispatch`; пустое значение
оставляет `https://api.nexus.chat`. `verify-ipa.sh` ищет строку endpoint'а в
бинарнике, поэтому IPA с другим (или неразвёрнутым) адресом не попадёт в
артефакты.

`localhost` с iPhone — это сам iPhone. Для телефона нужен адрес машины в
локальной сети, для симулятора подходит `http://127.0.0.1:8080`. Cleartext на
приватные адреса разрешён через `NSAllowsLocalNetworking`; на остальные хосты
ATS по-прежнему требует HTTPS.

## 7. Установка

IPA не подписан: сертификатов Apple, provisioning profiles и App Store Connect
в процессе нет. Устанавливать можно только через инструменты, которые
подписывают на стороне пользователя (AltStore, SideStore, Sideloadly, TrollStore
и подобные), со своим Apple ID. Это ограничение архитектуры, а не дефект
сборки: файл нельзя «просто открыть» на iPhone.

Перед установкой сверяйте версию, номер сборки и коммит на экране
«Настройки → О приложении» с манифестом артефакта.

## 8. Известные предупреждения

На прогоне висит отдельная проверка **Security audit** (RustSec). Она приходит
от GitHub-приложения, а не из этого workflow, и не влияет на его статус: job
`build` зелёный независимо от неё. Сейчас она показывает 4 advisories и одно
unmaintained-предупреждение в транзитивных зависимостях OpenMLS 0.9.2
(`crypto-bigint`, `curve25519-dalek`, `libcrux-kem`, `proc-macro-error2`) и
yanked-версию `sha2`. Починка требует обновления OpenMLS, а не нашего кода;
до этого `cargo audit` в `ci.yml` оставлен non-blocking осознанно.
