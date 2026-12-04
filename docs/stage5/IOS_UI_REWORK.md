# iOS: переработка интерфейса и закрытые дыры

**Дата:** 2026-12-02 · **Ветка:** `stage4-5`

Светлая тема по умолчанию, новая дизайн-система, и — важнее — починены функции,
без которых приложение не могло работать как мессенджер.

---

## 1. Что было сломано (не «некрасиво», а не работало)

| Проблема | Последствие | Исправление |
|---|---|---|
| `APIMessage.id` декодировался из `id`, а сервер отдаёт `message_id` | **История сообщений не декодировалась вообще** | `CodingKeys` приведены к контракту `internal/mvp` |
| `client_msg_id` = `"local-<uuid>"`, а колонка `messages.client_msg_id` имеет тип `uuid` | **Отправка падала на вставке в Postgres** — ни одно сообщение не уходило | `client_msg_id` = валидный UUID (он же локальный id до подтверждения) |
| Сессия не восстанавливалась: refresh-токен лежал в Keychain и не использовался | При каждом запуске — экран входа | `bootstrap()`: refresh → профиль → чаты |
| Не было обновления access-токена | Через ~15 минут любое действие падало с 401 | Авто-refresh + один повтор запроса в `APIClient` |
| Параллельные 401 делали несколько refresh подряд | Ротация токена инвалидировала сама себя, сессия «мигала» | Single-flight `refreshTask` в акторе |
| `POST /v1/chats/{id}/read` не вызывался | Счётчики непрочитанного не сбрасывались никогда | `markRead()` с монотонным `last_read_seq` |
| KeyPackage не публиковался на сервер | Собеседник не мог добавить устройство в MLS-группу | Публикация при запуске, только если на сервере нет годного |
| KeyPackage публиковался на каждом запуске | `UploadKeyPackage` делает `INSERT`, а не upsert — таблица росла мусором | Проверка `GET /v1/devices/{id}/keypackages` перед публикацией |
| Не было MLS-welcome | Вторая сторона не могла войти в группу | Первое сообщение несёт `commit` + `welcome` в одном конверте |
| `crypto.createGroup(chat.id) || true` | Отправка «успешна» в группу из одного участника — сообщение никто не прочитает | `ensureGroup` проверяет состав группы и бросает ошибку |
| `POST /v1/devices/{id}/revoke` с пустым телом | Сервер требует подпись ключом аккаунта → 400, отзыв не работал | Подпись `nexus-revoke-v1|userId|deviceId|issuedAt` |
| Черновики не сохранялись | Текст терялся при выходе из чата | `Drafts` в `UserDefaults` |
| Нет локального кэша | Офлайн — пустой экран, каждый вход — сеть | `ChatCache` (JSON в Application Support) |
| Нет пагинации | Грузились только последние 50 сообщений | Подгрузка при скролле к началу |

---

## 2. Криптографическая идентичность

Раньше `CryptoBridge.init` при **любой** ошибке `nexus_client_open` создавал новый
клиент. Это означало: повреждённый файл состояния, чужой ключ или занятый lock
молча приводили к новой MLS-идентичности — все группы терялись без сообщения.

Теперь:

| Ситуация | Поведение |
|---|---|
| Файла состояния нет (`state has no metadata`) | Создаём клиент — это первый запуск |
| `state authentication failed` / `truncated` / `bad state magic` | `CryptoError.stateUnreadable`, приложение показывает экран блокировки |
| `state belongs to another device identity` | `CryptoError.stateForeignIdentity` |
| `state file is already open by another writer` | `CryptoError.stateBusy` — «закройте приложение полностью» |
| Ошибка записи ключа в Keychain | `saveVerified` пишет и читает обратно; несовпадение — ошибка, а не «поехали дальше» |

`DeviceIdentity.loadOrCreate()` стал `throws`: ключ аккаунта и ULID устройства
сохраняются через `KeychainStore.saveVerified`, а `deviceId` переехал из
`UserDefaults` в Keychain (со миграцией старого значения).

`CryptoBridge.destroyState(deviceId:)` существует, но **никогда не вызывается
автоматически** — только как явное действие пользователя.

---

## 3. MLS bootstrap: как это работает теперь

```
A: createGroup(chatId)                  → epoch 0, участники [A]
A: addMember(KeyPackage B)              → commit + welcome, epoch 1, [A, B]
A: sendEnvelope(type: mls_commit, {commit, welcome})
A: sendEnvelope(type: mls_application, {ciphertext_hex})

B: получает mls_commit, группы нет      → joinGroup(welcome) → epoch 1, [A, B]
B: получает mls_application             → process() → plaintext
```

Проверки, которых раньше не было:

- `ensureGroup` не считается успешным, пока `members(groupId).count < 2`;
- если группа осталась с прошлой попытки (у собеседника не было KeyPackage),
  она **дополняется**, а не создаётся заново;
- если KeyPackage собеседника нет, отправка падает с понятной ошибкой и
  кнопкой повтора, а не уходит в пустоту;
- при открытии чата без локальной группы клиент догружает историю назад до
  `welcome` (до 20 страниц), иначе чат навсегда оставался нечитаемым.

`commit` и `welcome` — разные MLS-сообщения с разными адресатами. Транспортный
конверт `{commit, welcome}` — это упаковка, а не подмена протокола: получатель
без группы обязан использовать `welcome`, получатель с группой — `commit`.

---

## 4. Новый интерфейс

**Светлая тема по умолчанию**, тёмная — в настройках, третий вариант — «Система».

| Токен | Светлая | Тёмная |
|---|---|---|
| Фон | `#F6F7FB` | `#0F1116` |
| Карточка / входящий баббл | `#FFFFFF` | `#1C1F27` |
| Канва чата | `#EDF0F8` | `#0C0E13` |
| Исходящий баббл | `#4C7BFF` | `#5B7CFA` |
| Текст | `#111319` | `#F2F4F8` |
| Вторичный текст | `#757C8A` | `#9098A6` |

Фон не белый: `#F6F7FB` — мягкий холодный серый, чтобы белые бабблы читались,
а экран не «резал» глаз.

**Метрики:** строка 72 pt, аватар 54 pt, баббл — радиус 18 / стык 6, ширина до 302 pt,
поле ввода 40 pt. Всё в `Design/NexusTheme.swift`.

**Что появилось на экранах:**
- список: аватары с градиентом по имени, превью последнего сообщения, время, счётчик, поиск, pull-to-refresh, пустое состояние;
- чат: группировка сообщений по автору и времени, разделители дат, хвосты у последнего в группе, статусы, повтор отправки, автоскролл, подгрузка истории;
- новый чат: поиск по username с дебаунсом;
- настройки: профиль, выбор темы, устройства, версия;
- устройства: список с отзывом (подпись ключом аккаунта);
- экран блокировки, если криптосостояние не открылось.

---

## 5. Структура файлов

```
ios/Nexus/
  App/NexusApp.swift              AppSession: bootstrap, чаты, сообщения, MLS, канал NEXUS
  Core/API.swift                  DTO + клиент (single-flight refresh, read, keypackage, revoke)
  Core/Models.swift               ChatMessage, ChatItem, SystemCard, парсинг дат
  Core/Cache.swift                локальный кэш, черновики, haptics
  Core/Core.swift                 Keychain, identity, ULID
  Core/Realtime.swift             WebSocket-транспорт: тикет, реконнект, ACK
  Core/DeviceAttestation.swift    App Attest, когда сервер его просит
  Crypto/CryptoBridge.swift       классификация ошибок, joinGroup, epoch, members, addMember
  Crypto/RecoveryCrypto.swift     escrow: запечатывание ключа аккаунта ключом восстановления
  Design/NexusTheme.swift         цвета, шрифты, метрики, аватар
  Design/Components.swift         группы, поля, NXOTPField, пустые состояния
  Design/ChatBackdrop.swift       фон диалога и его настройки
  Features/Shell.swift            вкладки и переходы между ними
  Features/Chats.swift            список чатов, строка, новый диалог
  Features/Chat.swift             диалог: шапка, лента, композер; развилка на канал
  Features/SystemChat.swift       официальный канал: карточки событий, галочка, аватар
  Features/Contacts.swift         контакты из диалогов и поиск по username
  Features/Onboarding.swift       вход и начало регистрации
  Features/OTPVerification.swift  шесть цифр, повтор, честные причины отказа
  Features/RecoveryKey.swift      показ и подтверждение ключа восстановления
  Features/Profile.swift          профиль, устройства, удаление данных
  Features/Settings.swift         настройки и их разделы
  Features/SettingsScreens.swift  безопасность, устройства, поддержка, о приложении
  Features/EmailSettings.swift    адрес аккаунта и его смена по коду
  Features/Restrictions.swift     уровень доверия, лимиты, апелляция
```

---

## 6. Что осталось (и почему не сделано вслепую)

| Функция | Блокер |
|---|---|
| Отправка фото и файлов | Нужен сквозной тест chunked-загрузки (`/v1/attachments/*`) + шифрование вложений на устройстве |
| ~~Реалтайм (WS)~~ | Сделано: `GET /v1/ws` с одноразовым тикетом, диспетчер в `cmd/nexus-mvp`, клиент в `Core/Realtime.swift` |
| Двойные галки «прочитано» | Нужны события read-receipt от собеседника; сейчас галка = «сервер принял» |
| Группы > 2 устройств | Welcome доставляется только через сообщение чата; для нескольких устройств нужен отдельный канал |
| Пуш-уведомления | Токен публикуется, обработка APNs в приложении не написана |

Каждая строка требует прогона на двух устройствах с живым сервером.

---

## 7. Реалтайм

`GET /v1/ws?ticket=…&since_seq=…` — одно событие на устройство, `seq` монотонный.
Тикет одноразовый (60 c), access-токен в URL не передаётся. Клиент подтверждает
событие только после применения; неподтверждённые остаются в `device_outbox` и
приходят повторно. Подробный контракт — `API.md` §16.

Сервер: `internal/mvp/ws.go` (маршрут) + `internal/poc/delivery/ws.go` (насос) +
`Dispatcher` в `cmd/nexus-mvp`, без которого события уходили бы только при
переподключении.

## 8. Сборка

```bash
cd ios && xcodegen generate
xcodebuild -project Nexus.xcodeproj -scheme Nexus -configuration Release \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
```

CI (`ios-unsigned-ipa`) собирает IPA на пуш в `stage4-5` / `main`.
