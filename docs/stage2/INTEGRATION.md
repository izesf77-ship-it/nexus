# NEXUS — Integration: Go Transport ↔ MLS Crypto Core

**Дата:** 2026-11-30
**Статус:** контракт POC, переносится в Stage 2
**Связанные документы:** `PROTOCOL.md`, `API.md`, `POC_MESSAGE_DELIVERY.md`, `POC_CRYPTO_CORE.md`

---

## 1. Разделение ответственности

| Компонент | Знает | Не знает |
|---|---|---|
| Go-сервер | chat_id, device_id, размер, тип конверта, epoch-номер (для метаданных) | ключи, открытый текст, состав MLS-группы на уровне листьев |
| MLS-ядро (Rust) | ключи, эпохи, листья, commits | серверную маршрутизацию, БД, push |

Сервер — **delivery service**, а не участник группы. Он не вызывает OpenMLS и не хранит GroupInfo/секреты.

---

## 2. Идентификаторы

| Сущность | Значение |
|---|---|
| `chat_id` | ULID (26), он же `group_id` в MLS (`GroupId::from_slice(chat_id.as_bytes())`) |
| `device_id` | ULID; он же `identity` в MLS credential (opaque, не телефон) |
| `user_id` | ULID; не входит в MLS credential (приватность) |
| `message_id` | ULID, присваивает сервер |
| `client_msg_id` | UUIDv7, присваивает устройство |
| `event_id` | ULID, для дедупликации событий |
| `epoch` | u64 из MLS; сервер только хранит как метаданные |

---

## 3. Конверт

Сервер хранит `messages.payload` (JSONB) как непрозрачный блоб. Контракт:

```json
{
  "kind": "mls_application",
  "group_id": "01J8Z9K3M4N5P6Q7R8S9T0V1W2",
  "epoch": 7,
  "content_type": "application",
  "ciphertext": "base64url...",
  "sender_device_id": "01J8Z8...",
  "attachment": null
}
```

| `kind` | Назначение | Получатели | UI |
|---|---|---|---|
| `mls_welcome` | добавление устройства | только новое устройство | не показывать |
| `mls_commit` | смена эпохи (add/remove/update) | все текущие участники | не показывать |
| `mls_proposal` | предложение (add/remove/update) | все участники | не показывать |
| `mls_application` | пользовательские данные | все участники | показать |

`content_type` для `mls_application`:
- `application` — обычное сообщение/вложение-манифест;
- `reaction` — реакция (POC не реализует, зарезервировано);
- `edit` — новая версия сообщения (ссылка на `message_id`);
- `delete` — запрос удаления (tombstone).

**Правило:** сервер не парсит `ciphertext`, не логирует его и не пытается валидировать MLS-структуру. Он проверяет только: размер, `kind` из allowlist, членство отправителя, `group_id == chat_id`.

---

## 4. Потоки

### 4.1. Создание защищённого чата (1:1)

```mermaid
sequenceDiagram
  participant A as Device A (MLS)
  participant S as Go server
  participant B as Device B (MLS)
  A->>A: create_group(chat_id)
  B->>S: PUT /keys/keypackages (KeyPackage B)
  A->>S: GET /keys/keypackages/{userB}
  S-->>A: KeyPackage B
  A->>A: add_member(kp) → commit + welcome
  A->>S: POST messages {kind: mls_welcome, target_device: B}
  A->>S: POST messages {kind: mls_commit}
  S-->>B: welcome event
  B->>B: join_group(chat_id, welcome)
  S-->>B: commit event
  B->>B: process(commit) → epoch 1
```

Сервер может адресно доставить `welcome` только целевому устройству (поле `target_device_id`); POC доставляет всем — это безопасно, но избыточно.

### 4.2. Сообщение

```mermaid
sequenceDiagram
  A->>S: POST messages {kind: mls_application, ciphertext}
  S->>S: auth, membership, size, idempotency, tx + outbox
  S-->>B: WS event {seq, payload}
  B->>B: process(ciphertext) → plaintext
  B-->>S: ack(seq)
```

### 4.3. Добавление второго устройства B2

1. B2 генерирует KeyPackage и публикует.
2. Любое существующее устройство (A или B1) делает `add_member` → Commit + Welcome.
3. Commit рассылается всем текущим участникам, Welcome — только B2.
4. **Порядок commit'ов обязателен:** если два устройства одновременно делают commit, группа форкается. Сервер должен допускать только один «открытый» commit на чат (advisory lock / очередь), либо клиенты разрешают форк (POC не реализует).

### 4.4. Удаление устройства

1. Устройство-инициатор: `remove_member(leaf)` → Commit.
2. Commit доставляется всем, включая удаляемое (чтобы оно узнало).
3. Удалённое устройство не может расшифровать новые эпохи.
4. Сервер помечает устройство `revoked_at` и прекращает push (по команде пользователя).

---

## 5. Доставка, порядок, подтверждения

Используется ровно та же модель, что POC A:

| Свойство | Реализация |
|---|---|
| Порядок | `seq` на устройство; commit/application в одном потоке |
| At-least-once | outbox + повторное чтение неacked |
| Идемпотентность отправки | `client_msg_id` |
| Дедупликация получения | `event_id` + `(group, epoch, sender, generation)` на клиенте |
| Догон | `GET /sync?since_seq=` / WS `?since_seq=` |
| ACK | `ack(seq)`, кумулятивный |
| Backoff | 100 ms · 2^attempts, max 30 s, 10 попыток |

**Важно:** MLS-сообщения нельзя реордерить. Клиент обязан обрабатывать их в порядке `seq`; при разрыве — sync, а не «применить что есть». Если commit пришёл раньше application той же эпохи — это ошибка сервера/клиента, а не норма.

---

## 6. Хранение

| Данные | Где | Примечание |
|---|---|---|
| MLS ciphertext | `messages.payload` (JSONB) | непрозрачно, ≤ 64 KiB |
| Welcome | `messages.payload` | удалять после доставки (retention 30 дней) |
| KeyPackages | таблица `device_key_packages` (Stage 2) | одноразовые, пополняются клиентом |
| GroupInfo | **не хранится на сервере** | только у клиентов |
| Приватные ключи | только устройство | Keychain/Keystore |

Сервер не хранит `ratchet_tree`, `group_secrets`, `epoch_secrets`.

---

## 7. Валидация на сервере

| Проверка | Действие |
|---|---|
| `group_id == chat_id` | иначе 400 |
| отправитель — участник чата | иначе 403 |
| `kind` ∈ allowlist | иначе 400 |
| `ciphertext` ≤ 64 KiB (base64 decoded) | иначе 413 |
| `client_msg_id` валиден | иначе 400 |
| повтор `client_msg_id` | вернуть существующее |
| `target_device_id` (для welcome) | должен принадлежать участнику |

Сервер **не** проверяет подписи MLS, epoch, состав группы — это делает клиент.

---

## 8. Безопасность

- Сервер не логирует `ciphertext` (только длину и kind).
- Welcome содержит секреты для нового устройства; при логировании — redaction.
- Replay: MLS generation + `event_id` дедуп.
- MITM: safety number (сравнение вне канала); key transparency — не реализовано.
- Компрометация сервера: контент защищён, метаданные (кто, когда, размер) — нет.
- Удалённое устройство сохраняет уже расшифрованное — честно указывать в UI.

---

## 9. Изменения в Stage 2

| Документ | Изменение |
|---|---|
| `API.md` | `messages.type`: `mls_application|mls_commit|mls_proposal|mls_welcome`; `target_device_id` |
| `DATABASE.md` | `device_key_packages`, `messages.mls_epoch`, `messages.mls_kind` (опционально), `devices.last_seq` |
| `PROTOCOL.md` | уточнить, что `payload` для E2EE — непрозрачный конверт |
| `ARCHITECTURE.md` | `keys`-модуль становится обязательным для E2EE |

---

## 10. Открытые вопросы

1. Сериализация commit'ов на чат (advisory lock) — обязательно до групп.
2. Пополнение KeyPackages (клиент должен держать ≥ N).
3. Обработка форков/повторных commit'ов.
4. Размер Welcome при большом числе устройств.
5. Хранение истории на устройстве (SQLite + MLS state) и backup.
