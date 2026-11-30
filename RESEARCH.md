# NEXUS — Этап 0: Deep Research

**Статус:** завершён первый проход (source-verified), 2026-11-30
**Автор:** CTO / Architecture / Security / OSS Research (NEXUS)
**Связанные документы:** `ARCHITECTURE.md`, `PROTOCOL.md`, `SECURITY.md`, `THREAT_MODEL.md`, `DATABASE.md`, `API.md`, `INFRASTRUCTURE.md`, `LICENSES.md`, `ROADMAP.md`, `docs/adr/`

---

## 0. Резюме для принятия решений (TL;DR)

1. **Ни один из изученных серверов не берётся как кодовая база.** Все они — MTProto-совместимые (teamgram, gramsrv, owpengram, mytelegram, ferrite, opengram) либо незрелые/чужие по стеку (privchat, stoat, tinode). NEXUS строит собственный протокол, поэтому MTProto-слой (TL-схемы, auth key handshake, `pts/qts/seq`-семантика Telegram) не переносится. Переносятся **архитектурные паттерны**, проверенные в бою.
2. **Backend: Go, модульный монолит, PostgreSQL 17, один бинарник.** Это следует из зрелости Go-экосистемы мессенджеров (teamgram, gramsrv, tinode), простоты эксплуатации на одном VPS и лёгкости выделения модулей в сервисы позже. Rust (privchat) даёт производительность, но стоимость разработки и найма выше; C# (mytelegram/ferrite) технически хорош, но хуже ложится в выбранный стек и ops-модель.
3. **Протокол: собственный, HTTPS REST (JSON сейчас, Protobuf-совместимая схема) + WSS для событий.** Не gRPC для клиентов (мобильные сети, прокси, отладка), не MTProto. Ключевые инварианты: идемпотентность по `client_msg_id`, монотонный `seq` на устройство, догон через `/sync?since=`, at-least-once + дедупликация на клиенте.
4. **E2EE: MLS (RFC 9420) через OpenMLS (MIT) — и для 1:1, и для групп.** `libsignal` — **AGPL-3.0-only**, линковать в закрытые клиенты нельзя без раскрытия исходников; Signal-клиенты, Element X, SimpleX, Ferrite, Stoat, Tinode, Jami — GPL/AGPL, код не переиспользуем. `vodozemac` (Apache-2.0, Olm/Double Ratchet) — законный резервный вариант для 1:1, если MLS окажется слишком тяжёлым для MVP.
5. **Лицензионно чистый набор для ядра:** Go stdlib + Apache-2.0/MIT библиотеки (pgx, sqlc, chi/echo или std `net/http`, `coder/websocket`, `minio-go`, OpenMLS через Rust staticlib, `libphonenumber`, `imaging`). Всё GPL/AGPL — только чтение идей.
6. **Криптография не изобретается.** Сервер не видит открытый текст; ключи — на устройствах (Keychain/Secure Enclave, Android Keystore/StrongBox). Вложения в E2EE-чатах шифруются клиентом отдельным ключом на файл; сервер хранит только шифротекст и метаданные, минимально необходимые для доставки.
7. **Поддержка — собственный модуль** (тикеты, очередь, SLA, апелляции, Transparency Center), а не Chatwoot в ядре. Внешний helpdesk допускается только как мост через API для бэк-офиса.
8. **MVP:** регистрация/вход, устройства и сессии, личные чаты, текст + базовые вложения, realtime, синхронизация, push. Группы — следующий этап, каналы/сообщества — после.
9. **Инфраструктура на старте:** 1 VPS (8 vCPU / 16 GB / NVMe), PostgreSQL на нём же, S3-совместимое хранилище (R2/B2/MinIO), pgBackRest/WAL-G + restic, Prometheus/Grafana/Loki, Caddy. Ориентир: €60–120/мес + объектное хранилище.
10. **Главные риски:** сложность MLS для multi-device и восстановления ключей; push на iOS; модерация при E2EE; App Store/Google Play; юридические требования (GDPR/DSA); абьюз и стоимость поддержки. Все они разобраны в разделе 10.

---

## 1. Методика и достоверность

**Что делалось**

- Все 19 заявленных проектов и организаций проверены через GitHub API (лицензия, язык, звёзды, дата последнего коммита, размер).
- 16 репозиториев склонированы (`--depth 1`) в `_research/repos/`; для крупных — sparse/частично. Зафиксированы SHA коммитов (таблица 2.1).
- Читались: `go.mod` / `Cargo.toml` / `*.csproj`, `LICENSE`, схемы БД, миграции, обработчики API, тесты, конфиги развёртывания. Цитируются конкретные файлы и строки.
- Для SimpleX, Rocket.Chat, Jami, части Telegram-форков полный клон не делался (размер/время); использованы GitHub API, дерево файлов и точечные raw-чтения. Это помечено уровнем достоверности **C**.

**Шкала достоверности**

| Уровень | Значение |
|---|---|
| **A** | Репозиторий склонирован, прочитаны ключевые исходники, схемы, тесты; утверждения проверены по коду |
| **B** | Склонирован, прочитана часть кода; выводы по архитектуре и лицензии проверены, отдельные функции — нет |
| **C** | Изучены метаданные, README, дерево файлов, отдельные raw-файлы; поведение в рантайме не проверялось |
| **U** | Не подтверждено (заявлено в README/доках, реализации не найдено) |

**Чего исследование НЕ доказывает**

- Ни один сервер не запускался, нагрузочных тестов нет — производительность и стабильность не измерены.
- Числа тестов — это количество файлов/атрибутов `#[test]`/`test`, а не количество проходящих тестов и не покрытие.
- Оценки «LOC» приблизительные (сумма строк по расширениям, без vendor).
- Юридические выводы по лицензиям — инженерная интерпретация, не заключение юриста. Перед коммерческим запуском нужна проверка юристом.

---

## 2. Карта репозиториев

### 2.1. Сводная таблица (метаданные GitHub на 2026-11-30 + клон)

| # | Репозиторий | Язык | Лицензия | ★ | Последний коммит | LOC (прибл.) | Тесты | Уровень |
|---|---|---|---|---|---|---|---|---|
| 1 | teamgram/teamgram-server | Go | Apache-2.0 | 2 299 | 2026-10-26 | 192 293 | 22 `_test.go` | A |
| 2 | iamxvbaba/gramsrv | Go | Apache-2.0 | 149 | 2026-11-29 | 677 500 | ~1 040 тест-файлов | A |
| 3 | owpengram/owpengram-server | Go | Apache-2.0 | 60 | 2026-11-05 | 589 177 | ~808 | B |
| 4 | loyldg/mytelegram | C# | Apache-2.0 | 324 | 2026-11-22 | 281 378 | 8 тест-проектов | B |
| 5 | aykutalparslan/Telegram-Server (Ferrite) | C# | **AGPL-3.0-or-later** | 176 | 2026-09-24 | 114 594 | **0 тест-проектов** | A |
| 6 | opengram-server/opengram | C# | **нет LICENSE-файла** | 233 | 2026-06-06 | — | — | B |
| 7 | privchat/privchat | Rust | Apache-2.0 | 30 | 2026-11-28 | 126 758 | 38 интеграционных | A |
| 8 | tinode/chat | Go | **GPL-3.0** | 13 583 | 2026-11-22 | 51 156 | 21 файл | A |
| 9 | chatmail/core (Delta Chat) | Rust | **MPL-2.0** | 954 | 2026-11-23 | 92 477 | есть (не считали) | B |
| 10 | snikket-im/snikket-server | Lua | Apache-2.0 | 482 | 2026-10-23 | ~0.8 MB | нет | A |
| 11 | stoatchat/stoatchat | Rust | **AGPL-3.0-or-later** | 3 492 | 2026-11-28 | 50 969 | нет отдельного набора | B |
| 12 | RocketChat/Rocket.Chat | TypeScript | **MIT + ee/** | 46 524 | 2026-11-28 | 2.2 GB | много | C |
| 13 | savoirfairelinux/jami-daemon | C++ | **GPL-3.0** | 170 | 2026-11-26 | 220 MB | есть | C |
| 14 | simplex-chat/simplex-chat | Haskell | **AGPL-3.0** | 19 803 | 2026-11-29 | 596 MB | есть | C |
| 15 | matrix-org/matrix-rust-sdk | Rust | Apache-2.0 | 2 370 | 2026-11-27 | — | много | B |
| 16 | signalapp/libsignal | Rust | **AGPL-3.0-only** | 6 197 | 2026-11-24 | — | 895 `#[test]` | A |
| 17 | openmls/openmls | Rust | **MIT** | 1 082 | 2026-11-23 | — | 235 тестов | A |
| 18 | matrix-org/vodozemac | Rust | Apache-2.0 | — | 2026-11-24 | — | есть | B |
| 19 | Nekogram/Nekogram | Java | GPL-2.0 | 4 071 | 2026-11-13 | 688 MB | — | C |
| 20 | AyuGram/AyuGram4A | Java | GPL-2.0 | 2 140 | **2023-07-28** | 523 MB | — | C |
| 21 | forkgram/TelegramAndroid | Java | GPL-2.0 | 1 665 | 2026-11-29 | 920 MB | — | C |
| 22 | NextAlone/Nagram | Java | GPL-3.0 | 3 643 | 2026-11-30 | 1.8 GB | — | C |
| 23 | element-hq/element-x-ios | Swift | AGPL-3.0 | 976 | 2026-11-27 | — | — | C |
| 24 | element-hq/element-x-android | Kotlin | AGPL-3.0 | 2 539 | 2026-11-27 | — | — | C |
| 25 | signalapp/Signal-Android / Signal-iOS | Kotlin/Swift | AGPL-3.0 | 29 721 / 12 355 | 2026-11-23 / 19 | — | — | C |

### 2.2. Зафиксированные коммиты клонов

| Репозиторий | SHA | Дата |
|---|---|---|
| teamgram | `8adf26b` | 2026-10-26 |
| gramsrv | `01f4bff` | 2026-11-29 |
| owpengram | `fd71728` | 2026-11-05 |
| mytelegram | `1784e02` | 2026-11-22 |
| ferrite | `02b72d7` | 2026-09-24 |
| opengram | `e64a35e` | 2026-06-06 |
| privchat | `6515c27` | 2026-11-28 |
| tinode | `fd8801c` | 2026-11-22 |
| deltachat-core | `eb05e0c` | 2026-11-23 |
| snikket | `47054c8` | 2026-10-23 |
| stoat | `bd2417c` | 2026-11-28 |
| matrix-rust-sdk | `344188b` | 2026-11-27 |
| libsignal | `68ba4f5` | 2026-11-24 |
| openmls | `b792393` | 2026-11-23 |
| vodozemac | `1849931` | 2026-11-24 |
| jami | `f93e017` | 2026-11-26 |

---

## 3. Серверные реализации: разбор

### 3.0. Сводная матрица (по наличию кода/обработчиков, не по runtime)

Обозначения: **+** есть модуль/обработчики, **~** частично/заявлено, **—** не найдено, **?** не проверено. Матрица отражает **наличие кода**, а не то, что функция проверена в работе.

| Проект | Auth | 1:1 | Группы | Каналы | Медиа | Sync | Звонки | Тесты | Инфраструктура | Лицензия |
|---|---|---|---|---|---|---|---|---|---|---|
| teamgram | + | + | + | + | + | + (pts) | — | 22 файла | MySQL, Redis, Kafka, etcd, MinIO | Apache-2.0 |
| gramsrv | + | + | + | + | + | + (outbox/pts) | + (pion SFU, TURN) | ~1 040 файлов | PostgreSQL, Redis | Apache-2.0 |
| mytelegram | + | + | + | + | + | + (updates) | ? (TURN) | 8 проектов | MongoDB, RabbitMQ, Redis, MinIO | Apache-2.0 |
| ferrite | + | + | + | + | + | + | + (GroupCallMedia) | **0** | Cassandra, Kafka, Redis, MinIO | **AGPL-3.0** |
| owpengram | + | + | + | + | + | + | + | ~808 | PostgreSQL, Redis | Apache-2.0 |
| privchat | + | + | + | + | + | ~ (pts; `sync.rs` — заглушка) | — | 38 интеграционных | PostgreSQL, S3 | Apache-2.0 |
| tinode | + | + | + | ~ (топики) | + | + | ? (WebRTC-плагин) | 21 файл | MySQL/MongoDB, Redis | **GPL-3.0** |
| stoat | + | + (DM) | + (серверы) | + | + | + (delta) | + (LiveKit) | нет отдельного набора | ? | **AGPL-3.0** |

**Что это значит для NEXUS:** функционально «всё уже есть» у gramsrv/teamgram, но всё это — MTProto-серверы под Telegram-клиенты. Ценность для NEXUS — не функции, а **механика доставки и эксплуатации**: outbox, идемпотентность, seq/pts, бэкапы, лимиты. Поэтому в разделе 8 перечислены паттерны, а не модули для копирования.

### 3.1. Teamgram Server — эталон конвейера сообщений

**Что это.** Go-сервер, реализующий MTProto и Telegram API для официальных клиентов. 192k LOC, 1 968 файлов, 2 299★, Apache-2.0, активен (последний коммит 2026-10-26).

**Архитектура (проверено).**

- Мультисервисная: `app/bff/*` (по одному BFF на namespace API: `messages`, `updates`, `chats`, `users`, `passkey`, `qrcode`, `account`, `dialogs`, `files`), `app/interface/{gnetway,httpserver,session}`, `app/messenger/{msg,sync}`, `app/service/{authsession,biz,dfs,media,status,idgen,geoip}`. Транспорт — gRPC между сервисами, etcd для discovery, Kafka, MySQL, Redis, MinIO (`go.mod`, `teamgramd/third_party/*`).
- **Доставка сообщений** построена на паре inbox/outbox: входящее сообщение раскладывается по «ящикам» получателей (`app/messenger/msg/inbox/internal/core/inbox.sendUserMessageToInboxV2_handler.go`), а исходящие обновления устройствам отдаёт `app/messenger/sync` (`sync.updatesMe_handler.go`, `sync.updatesNotMe_handler.go`, `sync.pushUpdates_handler.go`).
- **Синхронизация по `pts`.** Каждое обновление получает последовательный номер; `app/messenger/msg/inbox/internal/core/pts_helper.go:9-21` пишет обновление в очередь `AddToPtsQueueE(ctx, userId, pts, ptsCount, update)`; таблица `user_pts_updates` хранит журнал для догона, `auth_seq_updates` — обновления «других устройств» (`teamgramd/deploy/sql/1_teamgram.sql`).
- **Дедупликация отправки.** `pkg/deduplication/redis_duplicate_messag.go`: ключ `duplicate_message_id_{user}_{random_id}`, `INCR` + TTL 60 c; при повторе возвращается закэшированный ответ (`PutDuplicateMessage`). Это ровно тот механизм, который нужен NEXUS вместо «надейся, что TCP не потеряет ответ».
- **Сессии.** `app/interface/session/internal/sess/auth_state.go` — маленький, но показательный автомат состояний авторизации (`AuthStateNew/WaitInit/Unauthorized` → `ErrAuthRestart`/`ErrAuthKeyUnregistered`); `main_auth_wrapper.go`, `session_invoke.go`, `session_outbound_queue.go` — обработка конкурентных RPC на одном соединении.
- **Passkeys и QR.** Есть BFF-слои `app/bff/passkey` и `app/bff/qrcode` — подтверждение, что passkey-сценарии в этой архитектуре реализуемы (но это MTProto-обвязка, не готовый модуль).

**Что реально работает.** Личные чаты, группы, каналы, медиа (MinIO + превью через `imaging`/`webp`/`goffmpeg`), обновления, авторизация по коду, сессии, device management — на уровне, достаточном для запуска с официальными клиентами (это и есть цель проекта). Тестов мало: 22 файла `_test.go` на 1 968 файлов — для NEXUS это антипример, а не образец.

**Что берём.**

| Компонент | Где | Что делает | Как используем |
|---|---|---|---|
| Модель inbox/outbox | `app/messenger/msg/inbox/...`, `app/messenger/msg/msg/...` | Разделение «записать входящее» и «отдать исходящее» | Свой `message_events` + `device_outbox` в PostgreSQL |
| `pts`-подобный курсор | `pts_helper.go`, `user_pts_updates` | Монотонный номер обновления на пользователя | Заменяем на `seq` на **устройство** (см. PROTOCOL.md) |
| Redis-дедуп | `pkg/deduplication/redis_duplicate_messag.go` | Идемпотентность по `random_id` | Свой dedup по `client_msg_id` c TTL + уникальным индексом в БД |
| Пайплайн превью | `app/service/dfs` (`imaging`, `webp`, `goffmpeg`) | Ресайз, webp, видео-тумбнейлы | Можно переиспользовать идеи; код Apache-2.0, но завязан на MTProto-модели |

**Что не берём.** MTProto/TL-схемы (`github.com/teamgram/proto`), MySQL-схему «как есть», микросервисную топологию с etcd/Kafka, BFF-слой. Причина: чужой протокол, чужая модель данных, высокая стоимость эксплуатации.

**Вывод.** Teamgram — лучший **учебник по конвейеру**: inbox/outbox, pts, дедуп, сессии. Как база — нет: 2 299★ не компенсируют привязку к MTProto и 22 теста.

---

### 3.2. gramsrv — эталон надёжности и эксплуатации (и предупреждение о размере)

**Что это.** Go-сервер, `module telesrv`, совместимый с Telegram Desktop/Android. 677k LOC, 2 275 файлов, ~1 040 тест-файлов, Apache-2.0, очень активен. `main` — монолит, `v2` — микро-сервисы Edge/Core/Egress/File/SFU (см. `AGENTS.md`, `README.md`).

**Архитектура (проверено).**

- Поток запроса: MTProto-клиент → `internal/mtprotoedge` (TCP+WS, handshake, auth keys, сессии, бюджеты) → `internal/rpc` (460 файлов: диспетчеризация TL, слои, изоляция паник, конвертеры) → `internal/app/*` (43 пакета бизнес-логики) → `internal/store` (postgres / memory / redisstore).
- **Транзакционный outbox.** `internal/rpc/outbox_dispatcher.go:44-60`: «batch-pushes updates from the PG transactional outbox to online sessions», `ClaimPending` использует `FOR UPDATE SKIP LOCKED`, воркеры разложены по «логическим шардам» (`outboxLogicalShards`), чтобы один пользователь всегда обрабатывался одной полосой, а разные — параллельно. Это готовый рецепт для NEXUS, только на своём протоколе.
- **Идемпотентность по отпечатку запроса.** `internal/rpc/message_idempotency.go:11-42`: SHA-256 от канонизированного TL-запроса **до** серверных мутаций (auto-entity, link preview, media persistence), чтобы повтор после потерянного ответа не считался новым сообщением. В комментариях явно описаны грабли: `clear_draft/background/update_stickersets_order` — одноразовые подсказки, их нельзя включать в отпечаток.
- **PostgreSQL + sqlc.** `sqlc.yaml`, `internal/store/postgres/sqlcgen`, миграции `deploy/migrations/NNNN_*.up.sql` + `.down.sql`, встроенные через `embed.FS` и применяемые на старте. Схема — единственный источник правды и для миграций, и для генерации.
- **Инфраструктура «в комплекте»:** встроенные SFU на pion (`internal/sfu`), TURN/STUN (`internal/turnsrv`), push (`internal/push`, APNs/FCM), admin-панель с RBAC (`internal/adminapi`, `cmd/telesrv-admin`), модерация и help (`internal/app/moderation`, `internal/app/help`).
- **Ops:** hardened Docker (read-only rootfs, `cap_drop: ALL`, pids limit), backup/restore-утилита (`cmd/gramsrv-backup`, `docs/backup-restore.md`), load-тесты (`cmd/telesrv-load`), health-эндпоинты.

**Что реально работает.** Огромный функционал: чаты, каналы, сообщества, реакции, опросы, stories, звёзды/подарки, боты, Bot API, звонки, админка. Но это Telegram-совместимость: протокол `github.com/iamxvbaba/td` (форк gotd/td), layer 233.

**Что берём.**

1. **Transactional outbox + SKIP LOCKED + lane sharding** — базовый паттерн доставки (`outbox_dispatcher.go`).
2. **Идемпотентность по канонизированному намерению** (`message_idempotency.go`) — в NEXUS это `client_msg_id` + fingerprint тела без «одноразовых» полей.
3. **sqlc + миграции как источник правды** — берём инструмент, не схему.
4. **Ops-подход:** backup/restore-утилита, load-тесты, hardened-контейнеры, readiness-логи.
5. **Идея встроенного SFU/TURN** — но только на этапе звонков, не в MVP.

**Что не берём.** `internal/rpc` на 460 файлов и `deps.go` на 126 KB — это цена совместимости с чужим протоколом; NEXUS такую цену платить не должен. MTProto edge, TL-слои, compat-хаки под конкретные клиенты — не нужны.

**Вывод.** Лучший инженерный референс по надёжности доставки и эксплуатации. Худший пример по управляемости: 677k LOC в одном репозитории, монолитный `rpc`-пакет, привязка к чужому протоколу. NEXUS берёт паттерны и дисциплину, но держит модули маленькими.

---

### 3.3. MyTelegram — CQRS/read-model, который не нужен на старте

**Что это.** C#/.NET, Apache-2.0, 324★, 281k LOC, 40 проектов, 8 тест-проектов, активен.

**Архитектура (проверено).** Полный CQRS: `MyTelegram.Domain/Aggregates`, `MyTelegram.Messenger.CommandServer` и `.QueryServer`, `MyTelegram.ReadModel.*` (InMemory/MongoDB), `MyTelegram.EventFlow` + `EventFlow.MongoDB`, `MyTelegram.EventBus.{RabbitMQ,Redis,Rebus}`, `MyTelegram.GatewayServer`, `MyTelegram.GrpcService`, `MyTelegram.MTProto`, `MyTelegram.AuthServer`, `MyTelegram.DataSeeder`.

**Что берём.** Идею разделения команд и чтения **внутри модулей** (не как инфраструктуру): запись — транзакция в PostgreSQL, чтение — проекции/индексы. Полезно для ленты чатов и поиска. Идею `Sagas` для многошаговых операций (создание группы + приглашения + системные сообщения).

**Что не берём.** EventFlow, MongoDB как read store, RabbitMQ, отдельные Command/Query-серверы — это преждевременная сложность для одного VPS. C# не выбираем: стек проекта — Go + Swift/Kotlin.

**Вывод.** Хороший учебник по CQRS и по тому, как выглядит «слишком много инфраструктуры» для стартапа.

---

### 3.4. Ferrite (Telegram-Server) — AGPL, C#, без тестов

**Что это.** C#/.NET, **AGPL-3.0-or-later**, 176★, 114k LOC, 12 проектов, **0 тест-проектов**, последний коммит 2026-09-24.

**Архитектура (проверено).** `Ferrite.Crypto`, `Ferrite.Core`, `Ferrite.Data`, `Ferrite.Services`, `Ferrite.Transport`, `Ferrite.TL` + `Ferrite.TL.Generator` + `Ferrite.TL.Schema`, `Ferrite.GroupCallMedia`, `Ferrite.AppHost`. Инфраструктура: Cassandra, Kafka, Redis, MinIO (`deploy/`, `Ferrite.AppHost`).

**Вердикт.** Двойной стоп-сигнал: AGPL-3.0 (закрытый продукт не может линковать) и полное отсутствие автотестов при 114k LOC. Изучать как пример слоистости TL — можно; использовать — нет. Отдельно фиксируем: README обещает «production-ready», но тестов нет — это ровно тот случай, когда README не доказательство.

---

### 3.5. PrivChat — интересные файлы и честный roadmap

**Что это.** Rust, Apache-2.0, 30★, 126k LOC, 481 файл, 38 SQL-миграций, 38 интеграционных тестов, активен.

**Архитектура (проверено).** WebSocket-сервер на `msgtrans` + собственный `privchat-protocol` (git-зависимость), слои `src/{auth,domain,dispatcher,handler,http,infra,middleware,model,offline,push,repository,rpc,security,server_event,service,sync}`. PostgreSQL, S3 (есть `tests/s3_*`, `tests/upload_multipart_e2e_test.rs`, `tests/resumable_upload_e2e_test.rs`, `tests/part_url_signing_test.rs`).

**Что реально работает.** Устройства (`device_manager.rs`, `device_sync_state.rs`), QR-логин (`tests/qr_login_integration_test.rs`), возобновляемые загрузки, S3 multipart, подписанные part-URL, sync-версии сущностей (триггеры `assign_privchat_*_sync_version()` в `migrations/001_baseline.sql`), `timeline_recovery_audit` (миграция `005`), тесты на права групп (`group_role_authz_db_test.rs`) и авторизацию отправки (`send_authorization_db_test.rs`).

**Что НЕ работает (важно).**

- **E2EE отсутствует.** `README.md:64` прямо перечисляет «message-body E2EE» в списке того, чего не хватает; `README.md:778` — это пункт дорожной карты («Signal, X3DH, Double Ratchet, safety number, secret chat»), а не реализация. То есть PrivChat — **не** криптографическая основа, что подтверждает предупреждение из брифа.
- `src/sync.rs` — заглушка: `SyncService::sync_messages` возвращает пустой `SyncData` с комментарием «временно». Реальная синхронизация живёт в других модулях (`pts.rs`, `device_sync_state.rs`), но заявленный «sync service» в этом файле не реализован. Это иллюстрация правила «проверяй код, а не README».

**Что берём.** Дизайн возобновляемых загрузок и подписанных part-URL, идею `sync_version` на сущность + аудит восстановления таймлайна, подход к device management. Код на Rust не переносим в Go-бэкенд, но контракты и тест-кейсы — да.

**Вывод.** Полезный источник идей для медиа и sync-аудита. Как основа — нет: 30★, один мейнтейнер, нет E2EE, часть модулей-заглушек.

---

### 3.6. Owpengram и Opengram — форки, а не самостоятельные проекты

- **owpengram/owpengram-server**: `go.mod` содержит `module telesrv` — тот же модуль, что у gramsrv; структура `internal/{app,store,rpc,mtprotoedge,...}` совпадает. Это **форк gramsrv**, а не независимая реализация. 60★, 589k LOC.
- **opengram-server/opengram**: README прямо говорит «является форком mytelegram»; C#/.NET 9, 233★, последний коммит 2026-06-06. **В корне нет LICENSE-файла** — юридически это красный флаг: использовать нельзя до выяснения прав.

**Вывод.** Оба — downstream-форки. Для исследования достаточно оригиналов (gramsrv, mytelegram). В NEXUS не включаем.

---

### 3.7. Tinode — GPL, монолит, без E2EE на сервере

**Что это.** Go, **GPL-3.0**, 13 583★, 51k LOC, монолит `server/` + `tinodego` клиент.

**Архитектура (проверено).** `server/{auth,db,store,push,media,ringhash,drafty,validate,templ}`; аутентификация подключаемая (`server/auth/anon`, `server/auth/basic`); топики с режимами доступа (`AccessMode`, `AuthLevel` в `server/auth/*`).

**E2EE.** Поиск по `*.go`/`*.md` не находит серверной реализации E2EE — шифрование в Tinode заявлено на уровне клиента/эксперимента, сервер его не обеспечивает. Отмечаем как **U** (не подтверждено).

**Что берём.** Модель топиков и режимов доступа (`RWP`-битовая маска: read/write/presence), идею подключаемых auth-провайдеров, простоту монолита.

**Что не берём.** Код (GPL-3.0), архитектуру presence через ringhash (не нужно на старте).

---

### 3.8. Delta Chat, Snikket, Stoat, Rocket.Chat, Jami — обзорно

- **Delta Chat (`chatmail/core`, Rust, MPL-2.0).** Локально-первичная модель: сообщения живут в локальной БД клиента, транспорт — email, E2EE — OpenPGP/Autocrypt, «verified groups» через SecureJoin. MPL-2.0 разрешает переиспользование файлов с сохранением copyleft на изменённые файлы — теоретически совместимо с закрытым продуктом, но email-транспорт NEXUS не подходит. Берём: идею локального стора как источника истины для UI и очередь исходящих.
- **Snikket (Lua, Apache-2.0).** Это **не сервер**, а обёртка развёртывания Prosody: `docker-compose.yml`, `ansible/`, `prosody.cfg.lua`, `coturn`. Переиспользуемого кода для NEXUS нет; берём ops-идеи (coturn, сертификаты, инвайты).
- **Stoat (Rust, AGPL-3.0-or-later).** Crates `bonfire` (HTTP API, v0.16.0), `delta` (события), `core`, `services`, `daemons`. 51k LOC. AGPL → только идеи: модель прав/RBAC, event-delta.
- **Rocket.Chat (TypeScript, MIT вне `ee/`, enterprise-лицензия внутри `ee/`).** Огромный (2.2 GB). Берём UX-идеи (треды, модерация, админка), код не берём.
- **Jami (C++, GPL-3.0).** P2P/SIP/ICE, децентрализация. Только идеи; GPL + C++ + P2P-модель несовместимы с централизованным MVP.

---

## 4. Reference-мессенджеры: что проверено

### 4.1. Matrix / Element

- `matrix-rust-sdk` — Apache-2.0, активен. `crates/matrix-sdk-crypto/Cargo.toml` — `license = "Apache-2.0"`, version 0.20.0. Крипто-стек Matrix построен на `vodozemac` (Olm/Megolm), а не на libsignal.
- Element X (iOS/Android) — **AGPL-3.0**, код не переиспользуем; UX-паттерны (верификация устройства, управление сессиями, recovery key) — изучаем.
- Ключевой вывод: **Apache-2.0 крипто-библиотека для Double Ratchet существует и пригодна для закрытого продукта** (`vodozemac`), но она реализует Olm/Megolm, а не MLS.

### 4.2. SimpleX

AGPL-3.0, Haskell, 19 803★. Архитектура: отсутствие глобального идентификатора, очереди SMP на релеях, E2EE поверх очередей. Код не переиспользуем (AGPL + Haskell). Берём **модель приватности**: минимизация метаданных, отсутствие телефонной книги как обязательной, отвязка идентификатора от аккаунта. Это влияет на дизайн `users`/`contacts` (см. THREAT_MODEL.md).

### 4.3. Прочее

Tinode — см. 3.7. Delta Chat — см. 3.8. Snikket — ops. Stoat — RBAC/события. Rocket.Chat — UX. Jami — P2P-идеи.

---

## 5. Telegram-клиенты и форки: только UX

Все пять — **GPL-2.0/GPL-3.0**, это производные официальных клиентов. Любое копирование кода в закрытые NEXUS-клиенты невозможно юридически. Изучаем только UX и списки функций.

| Проект | Лицензия | Активность | Что интересно | Вердикт |
|---|---|---|---|---|
| Nekogram | GPL-2.0 | активен (2026-11-13) | настройки приватности, «ghost mode», фильтры чатов, кастомизация | UX-идеи |
| AyuGram4A | GPL-2.0 | **последний коммит 2023-07-28** | анти-удаление, история редактирования, локальные теги | **устарел**; идеи — с осторожностью (спай-функции) |
| Forkgram | GPL-2.0 | активен | форк с фокусом наUX и «чистые» настройки | UX-идеи |
| Nagram | GPL-3.0 | активен | клиентские фичи, настройки | UX-идеи |
| NuGram | — | репозиторий не подтверждён (**U**) | заявлены клиентские улучшения | не исследован |

**Важное наблюдение.** Форки конкурируют количеством переключателей, включая «анти-удаление», «скрыть онлайн», «показывать историю редактирования». NEXUS должен взять **прозрачность** (индикатор редактирования, история изменений — см. п. 6.4), но **не** брать функции, которые ломают приватность других людей (скрытый онлайн при включённых read receipts, обход ограничений). Это и этическая, и продуктовая позиция: доверие — конкурентное преимущество (раздел «Поддержка»).

---

## 6. Криптография: что реально можно использовать

### 6.1. Лицензионная развилка

| Библиотека | Лицензия | Что даёт | Можно ли в закрытый продукт |
|---|---|---|---|
| `signalapp/libsignal` | **AGPL-3.0-only** (`Cargo.toml`, `LICENSE`) | X3DH/PQXDH, Double Ratchet, Sender Keys, key transparency, zkproofs, биндинги Swift/Java/Node | **Нет** без раскрытия исходников всего производного произведения |
| `openmls/openmls` | **MIT** (`LICENSE`, 235 тестов, fuzz) | MLS (RFC 9420): группы, epoch, welcome, commit, proposal | **Да** |
| `matrix-org/vodozemac` | **Apache-2.0** (`Cargo.toml`) | Olm (Double Ratchet для 1:1), Megolm (групповой ratchet) | **Да** |
| `matrix-sdk-crypto` | Apache-2.0 | Обвязка Matrix-комнат, device tracking | Да, но связана с моделью Matrix; как standalone — нет |
| Собственная реализация | — | — | **Запрещено** (правило 5 брифа) |

### 6.2. Вывод по архитектуре E2EE

- **1:1 и группы — MLS через OpenMLS.** Один протокол, одна библиотека, одна модель устройства (leaf в дереве). Multi-device решается естественно: каждое устройство — отдельный leaf, добавление/удаление — commit. Это резко снижает сложность по сравнению с «Signal-сессии на каждую пару устройств».
- **Цена MLS:** epoch-семантика, необходимость доставки commit/welcome, ограничения на конкурентные коммиты, размер группы. Для MVP с 1:1 и малыми группами это приемлемо; для каналов на 100k подписчиков MLS не масштабируется — там нужен отдельный режим (sender keys / server-side fan-out с шифрованием на ключе канала), который проектируется отдельно и не входит в MVP.
- **Резерв:** если MLS для 1:1 окажется слишком тяжёлым по latency/размеру, 1:1 переводится на `vodozemac` (Olm) — лицензия позволяет, протокол зрелый. Решение фиксируется ADR после прототипа.
- **libsignal не используем.** Это не «религиозный» выбор, а прямое следствие AGPL: закрытые клиенты NEXUS не могут линковать AGPL-код. Альтернатива — открыть клиенты под AGPL, но это противоречит бизнес-модели.

### 6.3. Что сервер видит и не видит

- Видит: идентификаторы, метаданные конверта (кто, кому, когда, размер), маршрут доставки, статусы, ключевые пакеты (публичные), шифротекст.
- Не видит: открытый текст, ключи устройств, ключи вложений (в E2EE-чатах), имена групп в E2EE-режиме (если включён «sealed» режим — отдельное решение).
- **Метаданные не защищены** так же, как содержимое. Это честно фиксируется в THREAT_MODEL.md; заявления «полная анонимность» не делаются.

### 6.4. Прозрачность истории изменений

Идея из брифа (и из PrivChat/форков): не скрывать факт редактирования. В NEXUS: `messages.edit_count`, `message_revisions` (кто/когда/что изменено — для UI «изменено», полная история доступна автору и получателю в пределах политики), удаление — «tombstone» с причиной, а не тихое исчезновение. Для E2EE это работает: ревизии — это новые шифротексты, сервер хранит их как обычные сообщения.

---

## 7. Лицензионная матрица и стратегия

| Компонент | Лицензия | Решение |
|---|---|---|
| Go, PostgreSQL, pgx, sqlc | BSD/MIT/Apache | использовать |
| `coder/websocket`, `minio-go` | MIT/Apache | использовать |
| OpenMLS | MIT | использовать (Rust staticlib + C/Swift/Kotlin FFI) |
| vodozemac | Apache-2.0 | резерв |
| libsignal | AGPL-3.0 | **не использовать** |
| teamgram/gramsrv/privchat/mytelegram | Apache-2.0 | идеи/паттерны; код — точечно, с проверкой зависимостей |
| Tinode, Jami | GPL-3.0 | **не использовать** |
| SimpleX, Ferrite, Stoat, Element X, Signal clients | AGPL-3.0 | **не использовать** |
| Delta Chat | MPL-2.0 | не использовать (email-модель), идеи |
| Telegram-форки | GPL-2.0/3.0 | **не использовать** |
| Rocket.Chat | MIT + ee | не использовать (TS/масштаб) |
| Chatwoot/Zammad/FreeScout | AGPL/MIT (см. LICENSES.md) | только как внешний сервис по API, не линковать |

**Правило NEXUS:** в репозиторий попадает только код с лицензией Apache-2.0/MIT/BSD/MPL-2.0-совместимой, с фиксацией в `LICENSES.md` и автоматической проверкой (`go-licenses`, `cargo-deny`, `licensee` для клиентов) в CI.

---

## 8. Что переиспользуем, что пишем сами

### 8.1. Переиспользуем (библиотеки/инструменты)

| Задача | Решение | Лицензия |
|---|---|---|
| HTTP/WS | std `net/http` + `coder/websocket` | MIT |
| БД | PostgreSQL 17 + `pgx/v5` + `sqlc` + `goose` | MIT/Apache |
| Файлы | S3 API через `minio-go` | Apache-2.0 |
| Телефоны | `nyaruka/phonenumbers` | MIT |
| Картинки | `disintegration/imaging` + `chai2010/webp` | MIT/Apache |
| E2EE | OpenMLS (Rust) + UniFFI-биндинги | MIT |
| Push | APNs (HTTP/2, JWT) и FCM HTTP v1 | SDK |
| Наблюдаемость | Prometheus + Grafana + Loki + OpenTelemetry | Apache-2.0 |
| Резервные копии | pgBackRest/WAL-G + restic | MIT/Apache |

### 8.2. Пишем сами (и почему)

| Компонент | Почему сами | Сложность |
|---|---|---|
| Протокол NEXUS (REST+WSS, seq/ack/idempotency) | Готового нет; MTProto несовместим | высокая |
| Модуль auth/session/device | Нужны passkeys + QR-linking + device verification | высокая |
| Конвейер сообщений (outbox, fan-out, sync) | Паттерны есть, реализации под наш протокол нет | высокая |
| Группы/каналы/права | Модель данных уникальна | средняя |
| Медиа-пайплайн (chunked, resume, scan) | Частично есть идеи (privchat), код не переносим | средняя |
| Support Center + апелляции + Transparency | Готовые helpdesk не встраиваются в продукт | средняя |
| E2EE-обвязка (key packages, device verify, backup) | Библиотека даёт крипто, не даёт продукт | очень высокая |
| Клиенты iOS/Android | Нет свободных закрытых клиентов | очень высокая |

---

## 9. Архитектурные выводы (кратко; детали — в ARCHITECTURE.md)

1. **Модульный монолит на Go**, 12 логических модулей, один бинарник, PostgreSQL. Границы модулей — интерфейсы (`internal/<module>/api.go`), чтобы позже вынести в сервис.
2. **Транспорт:** HTTPS REST для команд, WSS для событий; JSON в MVP, Protobuf-схема с первого дня (контракт), переключение без ломки API.
3. **Синхронизация:** на устройство — монотонный `seq`; события пишутся в `device_outbox` в той же транзакции, что и сообщение; клиент подтверждает `ack(seq)`; догон — `GET /v1/sync?since_seq=`.
4. **Идемпотентность:** `client_msg_id` (UUIDv7) + уникальный индекс `(sender_device_id, client_msg_id)`; повтор возвращает тот же результат.
5. **Медиа:** presigned multipart upload, контент-адресация по SHA-256, отдельный ключ на файл в E2EE.
6. **E2EE:** MLS/OpenMLS, устройства = leaf, ключи в Keychain/Keystore, сервер — только маршрутизация.
7. **Поддержка:** собственные тикеты/очередь/SLA/апелляции + Transparency Center; внешний helpdesk — только мост.
8. **Инфраструктура:** 1 VPS + S3 + бэкапы; Redis только когда появится реальная потребность (presence/rate limit на нескольких инстансах).

---

## 10. Риски

| # | Риск | Вероятность | Влияние | Митигация |
|---|---|---|---|---|
| 1 | MLS + multi-device сложнее, чем кажется | высокая | высокое | прототип 1:1 на OpenMLS до MVP; fallback — vodozemac для 1:1 |
| 2 | Потеря устройства = потеря истории | высокая | высокое | key backup (шифрованный, с recovery key), явный UX, тесты восстановления |
| 3 | Push на iOS: silent push не гарантирован | высокая | среднее | обычные alert-push с E2EE-конвертом; фоновая догрузка при открытии |
| 4 | Модерация при E2EE | высокая | высокое | клиентские жалобы с приложением расшифровки, прозрачные правила, апелляции |
| 5 | App Store/Google Play: требования к E2EE, аккаунтам, удалению данных | средняя | высокое | ранняя подготовка политик, in-app account deletion, отчёт о шифровании |
| 6 | Юридические требования (GDPR, DSA, возраст) | средняя | высокое | DPA, retention policy, age gate, EU-хостинг |
| 7 | Абьюз и стоимость поддержки | высокая | среднее | лимиты, антиспам, диагностика до тикета, SLA по нагрузке |
| 8 | Один основатель/малая команда | высокая | высокое | жёсткий scope MVP, отказ от звонков/ботов на старте |
| 9 | «Ещё один мессенджер» — проблема сети | высокая | высокое | ниша (приватность + поддержка + прозрачность), импорт контактов, инвайты |
| 10 | Технический долг из-за копирования паттернов MTProto | средняя | среднее | собственные инварианты, тесты на протокол, ревью |

---

## 11. Открытые вопросы (нужны решения заказчика)

1. **Юрисдикция и хостинг** (EU? РФ? иное) — влияет на GDPR/COPPA, хранение метаданных, push-провайдеров.
2. **Регистрация:** телефон обязателен или допускаем email/username-only? От этого зависит SMS-стоимость и приватность.
3. **E2EE по умолчанию** для всех чатов или опционально? Влияет на поиск, бэкапы, модерацию, миграцию.
4. **Монетизация:** донаты/премиум-функции без рекламы? (обязательных подписок быть не должно).
5. **Команда и бюджет:** сколько разработчиков, есть ли iOS/Android-специалисты; это определяет сроки.
6. **Платформенный приоритет:** iOS-first или Android-first (влияет на push и review).
7. **Готовность открыть часть кода** (сервер/клиенты) — если да, AGPL-варианты (libsignal/Signal-клиенты) становятся допустимыми.

---

## 12. Приложение: как воспроизвести исследование

```powershell
# клоны (пример)
git clone --depth 1 https://github.com/teamgram/teamgram-server _research/repos/teamgram
git clone --depth 1 https://github.com/iamxvbaba/gramsrv _research/repos/gramsrv
git clone --depth 1 https://github.com/loyldg/mytelegram _research/repos/mytelegram
git clone --depth 1 https://github.com/privchat/privchat _research/repos/privchat
git clone --depth 1 https://github.com/aykutalparslan/Telegram-Server _research/repos/ferrite
git clone --depth 1 https://github.com/openmls/openmls _research/repos/openmls
git clone --depth 1 https://github.com/signalapp/libsignal _research/repos/libsignal
git clone --depth 1 https://github.com/matrix-org/vodozemac _research/repos/vodozemac

# проверки
Select-String -Path **/*_test.go -Pattern 'func Test' | Measure-Object
gh api repos/<owner>/<repo> --jq '{license:.license.spdx_id, pushed:.pushed_at, stars:.stargazers_count}'
```

**Следующий шаг:** `ARCHITECTURE.md` (компоненты, границы, потоки), затем `PROTOCOL.md` (контракт), `DATABASE.md`, `API.md`, `SECURITY.md`, `THREAT_MODEL.md`, `INFRASTRUCTURE.md`, `LICENSES.md`, `ROADMAP.md`, ADR-0001…0006.

---

*Документ фиксирует состояние на 2026-11-30. Все утверждения уровня A проверены по клонам, указанным в таблице 2.2. Утверждения уровня C требуют подтверждения перед принятием решений.*
