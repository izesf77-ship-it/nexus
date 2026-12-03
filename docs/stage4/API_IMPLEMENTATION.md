# API Implementation

Реализованные группы: /v1/accounts, /v1/auth/{login,refresh,logout,logout-all},
/v1/users/{me,search,by-username,id}, /v1/devices (+keypackages, push-token),
/v1/sessions, /v1/ws-ticket, /v1/chats/direct, /v1/chats, /v1/chats/{id}/messages,
/v1/chats/{id}/read, /v1/sync, /v1/sync/ack, /v1/contacts, /v1/blocks,
/v1/attachments/uploads + chunks + complete + download,
/v1/recovery/{fetch,rotate,status}.

Recovery key: клиент генерирует ключ сам, сервер хранит Argon2id производного секрета и
запечатанный ключ аккаунта (escrow). `POST /v1/accounts` больше не возвращает
`recovery_key`. Подробности — docs/stage5/RECOVERY.md.

Формат ошибок: application/problem+json (code/detail).
OpenAPI в api/openapi.yaml не обновлён под все MVP endpoints — известный долг.
