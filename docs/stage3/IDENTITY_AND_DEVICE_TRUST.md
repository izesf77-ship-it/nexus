# Identity and Device Trust (Stage 3, Task 2)

**Статус:** дизайн + ADR-0011 (proposed). Реализация — Stage 4.
**Важно:** в Stage 3 сервер по-прежнему может подменить устройство на уровне
credential; это осознанный незакрытый риск, а не «сделано».

---

## 1. Термины (разделяем строго)

| Понятие | Что это | Кто владеет |
|---|---|---|
| **Account** | пользователь (`user_id`, ULID) | сервер + пользователь |
| **Device** | экземпляр приложения (`device_id`) | пользователь |
| **Device identity key** | долговременный Ed25519 ключ устройства | устройство (Keychain/Keystore) |
| **MLS credential** | BasicCredential с `identity = device_id` | устройство |
| **MLS leaf** | позиция устройства в дереве группы | группа |
| **MLS KeyPackage** | одноразовый пакет для добавления | устройство, публикуется |
| **Session** | авторизованный доступ устройства к API | сервер + устройство |
| **Revocation** | отзыв устройства (сессия + MLS remove) | пользователь/сервер |

Одно устройство ≠ аккаунт. Аккаунт может иметь N устройств; у каждого — своя
криптоидентичность и свой leaf.

## 2. Угроза, которую нельзя игнорировать

Сейчас сервер хранит только `device_id` и публичный KeyPackage. Если сервер
(или атакующий с доступом к БД) подменит KeyPackage при добавлении устройства,
он сможет вставить свой leaf и читать группу. Пользователь заметит это только
по safety number, если сравнит его вручную.

Требование: **сервер не должен иметь возможности незаметно заменить
криптографическую идентичность устройства**.

## 3. Варианты

| Вариант | Плюсы | Минусы | Вердикт |
|---|---|---|---|
| A. Только MLS BasicCredential (`device_id`) | просто, уже есть | сервер полностью доверенный; подмена не детектируется | недостаточно |
| B. Account signing key подписывает device certificates | сервер не может подделать; офлайн-проверка; привычная модель (Matrix cross-signing) | нужен механизм создания/хранения account key и подтверждения нового устройства | **выбран** |
| C. Цепочка X.509-подобных сертификатов | стандартно | лишняя сложность, PKI, revocation lists | избыточно |
| D. Своя схема привязки credential к аккаунту | гибко | риск самодельной криптографии | отклонено |
| E. Key transparency | обнаруживает подмену глобально | сложно, нужен лог/госсип | Stage 5, дополняет B |

## 4. Предлагаемая модель (ADR-0011)

### 4.1. Ключи

- Каждое устройство: **device key** Ed25519 (уже есть, `SignatureKeyPair`).
- Аккаунт: **account signing key** Ed25519, создаётся на первом устройстве.
  Приватный ключ хранится в Keychain/Keystore **первого устройства** и в
  recovery-хранилище (зашифрованный backup), не на сервере.
- Сервер хранит только публичный account key и подписанные сертификаты.

### 4.2. Device certificate

```json
{
  "version": 1,
  "account_id": "01J8...",
  "device_id": "01J8...",
  "device_pubkey": "base64...",
  "issued_at": "2026-11-30T10:00:00Z",
  "capabilities": ["mls", "push"],
  "signature": "base64(account_key.sign(canonical_json))"
}
```

Правила:

- сертификат подписывается account key;
- сервер **проверяет** подпись при регистрации устройства, но не может
  создать новый без ключа;
- при добавлении устройства в MLS клиент включает сертификат в проверяемый
  контекст (например, в `AAD` KeyPackage или в отдельное сообщение) и
  проверяет, что `device_pubkey` совпадает с credential leaf;
- safety number считается по (account_id, device_pubkey) — подмена устройства
  меняет число.

### 4.3. Новое устройство

1. Новое устройство генерирует device key.
2. Показывает QR с `device_pubkey` + nonce.
3. Существующее устройство сканирует, показывает код подтверждения,
   подписывает сертификат account key.
4. Сервер регистрирует сертификат, проверяет подпись и уникальность ключа.
5. Другие устройства видят «добавлено устройство» и могут проверить
   safety number.

Без существующего устройства — восстановление через recovery key (account key
backup) с задержкой 24 часа и уведомлением.

### 4.4. Отзыв

- Account key подписывает `revocation` для device_id (+ timestamp, reason).
- Сервер: помечает устройство revoked, отзывает сессии, рассылает MLS remove
  (Commit) во все группы.
- Клиенты: при получении revocation проверяют подпись и удаляют leaf.
- Потерянное устройство: отзыв с другого устройства или recovery.

### 4.5. Что это даёт и чего не даёт

Даёт:

- сервер не может выдать свой ключ за устройство пользователя;
- подмена KeyPackage детектируется при проверке сертификата/safety number;
- отзыв проверяем офлайн.

Не даёт:

- защиты, если пользователь не сравнил safety number (key transparency —
  Stage 5);
- защиты от компрометации account key (тогда атакующий — «пользователь»);
- анонимности (account_id — псевдоним, но метаданные видны).

## 5. Схема БД (предложение)

```sql
CREATE TABLE account_keys (
    account_id   text PRIMARY KEY REFERENCES users(id),
    public_key   bytea NOT NULL,
    created_at   timestamptz NOT NULL DEFAULT now(),
    revoked_at   timestamptz
);

CREATE TABLE device_certificates (
    device_id    text PRIMARY KEY REFERENCES devices(id),
    account_id   text NOT NULL REFERENCES account_keys(account_id),
    public_key   bytea NOT NULL UNIQUE,
    certificate  bytea NOT NULL,
    issued_at    timestamptz NOT NULL,
    revoked_at   timestamptz,
    revocation   bytea
);
```

Индексы: `device_certificates(account_id, revoked_at)`, уникальность
`public_key` (нельзя два устройства с одним ключом).

## 6. API (эскиз)

```
POST /v1/devices/certificates          # загрузить сертификат (проверка подписи)
GET  /v1/users/{id}/devices            # список с сертификатами и статусом
POST /v1/devices/{id}/revoke           # подписанный revocation
GET  /v1/account/key                   # публичный account key
```

## 7. Что реализовано в Stage 3

- Разделение понятий зафиксировано в документации и ADR-0011.
- В серверной модели есть `devices`, `auth_token_hash`, отзыв (`revoked_at`),
  KeyPackages (в POC — генерация на клиенте, публикация не реализована).
- Сертификатов, account key и проверки подписи **нет**.

## 8. Открытые вопросы

1. Где хранить account key при нескольких устройствах (только primary?).
2. Как проводить recovery без потери доверия (social recovery?).
3. Включать ли сертификат в MLS credential напрямую (ограничение размера).
4. Нужна ли ротация account key и как её подтверждать.
5. Совместимость с key transparency (Stage 5).
