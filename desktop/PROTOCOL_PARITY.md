# Протокол Desktop и актуальный iOS

Сверено с iOS d2e48a662f6da6632e3ff2cd0624d690498ae7cc, Desktop base 6245172c6d5a949bfed0bcc793f506c0b70882ef. Только Desktop, без изменения сервера и production-запросов.

## Избранное

- Реальный идемпотентный POST /v1/chats/saved, это singleton group saved=true, created_by=account, member_count=1, my_role=owner. Проверяем этот контракт и собственный активный device в ростере.
- Не подменяем MLS своими правилами: именно для Избранного iOS Core/CryptoPrimitives.swift SavedHistory использует NXSV01 (HKDF-SHA256(seed, salt=ownerID, info=nexus.saved.history.v1), ChaCha20-Poly1305, nonce 12 байт, AAD=NXSV01+ownerID+"|"+chatID). В остальных чатах по-прежнему MLS.
- Производный root хранится в защищённом session.bin, не seed. OS safeStorage обязателен. Старый клиентский сеанс, сохранённый до 0.13, не содержит этого root; пользователь должен выйти и войти с recovery key, чтобы открыть Избранное. Не просим/не логируем ключ самостоятельно. На своих устройствах заметка может расшифроваться после recovery, поэтому здесь нет MLS forward secrecy относительно компрометации account seed.
- Текст, правки, вложения, пересылка и загрузка более ранних записей используют один format NXSV01. Отправитель должен быть собственным аккаунтом; старые сообщения с отозванного устройства остаются читаемыми, если AEAD подтверждён: так работает общий account-key. Дубликаты последовательности, изменённый sender/device/msg ID, посторонний участник или неизвестный root не пропускаются.

## Canonical direct и неразрешённые переходы

- Для legacy first commit без rekey= true, если сервер передал created_by, не-инициатор не создаёт независимую группу и не расходует peer keypackage. Ждём Welcome от создателя.
- Новый iOS reset protocol позволяет rekey=true и замену активной группы (см. internal/mvp/mls_commit.go, iOS NexusApp.swift applyCommit и Rust join_group replace_old_group). Desktop пока не имеет проверенной strict replacement transaction. Уже существующая группа при чужом rekey=true блокируется, ACK не продвигаем, текущую безопасную историю не уничтожаем. Новый Welcome без старой группы по-прежнему идёт через проверенный joinGroup с GroupId/подписью sender/ростером. Полная замена rekey с проверками, повтором, rollback и 2-device тестом — отдельный этап.
- Добавление/удаление/выход из существующей MLS-группы **не вводим небезопасно**: groups.go AddChatMember коммитит roster до доставки MLS commit; RemoveChatMember отправляет MLS commit перед закрытием строки roster; необязательный commit и серверный UUID не гарантируют атомарность, клиентскую идемпотентность и recoverable на сбое. Нужен контракт согласованного перехода/журнал и доказательства двух устройств. Создание новой группы сохранено.
- Смена username требует перепривязки recovery HKDF/escrow AAD (username участвует в derivation). iOS простой PATCH не доказывает safe migration. Остаётся блокировка, чтобы не потерять восстановление.

## Звонки и очередь

- Распознаются ровно пять типов call.invite/accept/reject/cancel/end, проверяются peer, инициатор, actor, тип, state/status и принадлежность текущему direct chat. Серверный timeout actor_id="" допустим только для корректного call.end missed/timeout. Неизвестный тип, неправильный ID/actor, отсутствующий chat, неожиданные LiveKit credentials в outbox payload, пропуск или конфликт — ACK halt. Удалённый чат/вышедший участник требуют отдельно доказуемой historical membership; пока отказ вместо молчаливого пропуска.
- Call event hook получает очищенные только публичные metadata; no credentials; вызов выполняется в serial chain, идемпотентное состояние звонка должно сверяться с authoritative GET. Сам по себе event не означает принятие звонка или запуск медиа.
- Сырые NXEK bytes (включая заведомо повреждённые версии) не рендерятся, не попадают в chat cache, preview, history или log. Это зарезервированный binary prefix; современных обычных текстовых сообщений это не затрагивает (они внутри JSON v2), legacy bare UTF8, начинающийся с NXEK, сознательно не показывается ради защиты от утечки key material. Валидный header с соответствием chatId проходит только после authenticated MLS process от известного peer device в текущем direct chat. Call hook должен проверять key/epoch/roster/peer, Buffer обнуляется по окончании callback. Сохраняются только ID/seq/sender/device и хеш шифротекста, а не ключи. Для outgoing NXEK pending journal содержит только MLS ciphertext и idempotence; normal sends могут восстановить точно этот pending без новой генерации ключа.
- При обнаружении MLS epoch change либо блокировки вызов onCallEpochChanged(chatID,epoch|null). Эти callbacks находятся внутри serial chain: нельзя ждать public методы, которые повторно захватывают serial chain.
- ACK требует подтверждения сообщения или скрытого authenticated control; недоступный plaintext не считается обработанным. История/кэш ограничены: больше 20 000 control IDs или длинный backlog после усечения 500 items может требовать отдельной безопасной обработки, а не автоматического ACK пропущенного. Работа звонков как таковых и E2EE не доказаны этой протокольной задачей.

## Проверки

- `node --test tests/protocol-parity.test.cjs`: независимый Python cryptography HKDF/ChaCha20-Poly1305 fixed vector, реальный core/fixture Saved route+send/edit+restart+другой sender device+account key, отсутствие ключей/текста в сетевых запросах, strict roster/device/sequence, old session fail-closed, legacy canonical guard, валидные и неверные call events, binary control isolation, direct rekey refusal. MLS transport adapter здесь fixture, не замена нативного interop.
- Existing core tests: 31 pass и 12 skipped в локальной Linux без Rust sidecar. Полная native regression нужна на Windows CI.
- Vite/TypeScript build succeeded; renderer fixture verifies real Saved route and UI send.
- Не проверено на физических устройствах Windows↔iPhone и production deployment.
