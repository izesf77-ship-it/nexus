-- +goose Up
-- Галочка у человека.
--
-- До этой миграции `verified` мог быть только у системного аккаунта
-- (`users_verified_is_system_check`). Продукт вырос: подтверждённый аккаунт
-- нужен людям — авторам, редакциям, поддержке. Ограничение снимается, но
-- вместо него появляется более точное: галочку нельзя поставить «просто так»,
-- у неё должен быть записанный источник.
--
-- Что это меняет в модели угроз: раньше подделать галочку было нельзя даже
-- ошибкой в коде — база не давала. Теперь её даёт только строка в
-- `verification_grants`, а её пишет оператор через `cmd/nexus-verify`.
-- Приложение не имеет эндпоинта, который трогает `verified`, поэтому
-- массово выдать галочку из API по-прежнему нельзя. Каждая выдача и отзыв
-- остаются в таблице с автором и причиной — это и есть замена constraint'у.

ALTER TABLE users ADD COLUMN IF NOT EXISTS verified_at timestamptz;

CREATE TABLE IF NOT EXISTS verification_grants (
    id          bigserial PRIMARY KEY,
    user_id     text NOT NULL REFERENCES users (id) ON DELETE CASCADE,
    granted_by  text NOT NULL,
    note        text,
    granted_at  timestamptz NOT NULL DEFAULT now(),
    revoked_at  timestamptz,
    revoked_by  text
);

-- Один активный грант на аккаунт: история отзывов остаётся, но две
-- одновременные выдачи невозможны.
CREATE UNIQUE INDEX IF NOT EXISTS verification_grants_active_idx
    ON verification_grants (user_id) WHERE revoked_at IS NULL;

ALTER TABLE users DROP CONSTRAINT IF EXISTS users_verified_is_system_check;

-- Галочка без имени бессмысленна: её не к кому привязать в интерфейсе.
ALTER TABLE users DROP CONSTRAINT IF EXISTS users_verified_has_username_check;
ALTER TABLE users ADD CONSTRAINT users_verified_has_username_check
    CHECK (NOT verified OR (username IS NOT NULL AND length(btrim(username)) > 0));

-- Существующие подтверждённые аккаунты (системный) получают грант задним
-- числом, иначе новый триггер счёл бы их состояние нарушением.
INSERT INTO verification_grants (user_id, granted_by, note)
SELECT u.id, 'migration-0017', 'подтверждён до появления журнала выдачи'
FROM users u
WHERE u.verified
  AND NOT EXISTS (SELECT 1 FROM verification_grants g
                  WHERE g.user_id = u.id AND g.revoked_at IS NULL);

UPDATE users SET verified_at = coalesce(verified_at, created_at) WHERE verified;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION nexus_guard_verification() RETURNS trigger AS $$
BEGIN
    IF TG_OP = 'UPDATE' THEN
        IF NEW.verified AND NOT OLD.verified THEN
            IF NOT EXISTS (SELECT 1 FROM verification_grants g
                           WHERE g.user_id = NEW.id AND g.revoked_at IS NULL) THEN
                RAISE EXCEPTION 'verified requires a recorded grant'
                    USING ERRCODE = '23514';
            END IF;
            NEW.verified_at := now();
        ELSIF NOT NEW.verified THEN
            NEW.verified_at := NULL;
        END IF;
    ELSIF TG_OP = 'INSERT' AND NEW.verified THEN
        -- Строка пользователя создаётся раньше, чем грант (внешний ключ),
        -- поэтому человеку галочку ставит только последующий UPDATE.
        -- Исключение — сид системного аккаунта: он один и создаётся
        -- миграцией 0011 сразу подтверждённым.
        IF NOT NEW.is_system THEN
            RAISE EXCEPTION 'verified cannot be set on insert; grant it after the row exists'
                USING ERRCODE = '23514';
        END IF;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;
-- +goose StatementEnd

DROP TRIGGER IF EXISTS users_guard_verification ON users;
CREATE TRIGGER users_guard_verification
    BEFORE INSERT OR UPDATE OF verified ON users
    FOR EACH ROW EXECUTE FUNCTION nexus_guard_verification();

-- +goose Down
DROP TRIGGER IF EXISTS users_guard_verification ON users;
DROP FUNCTION IF EXISTS nexus_guard_verification();
ALTER TABLE users DROP CONSTRAINT IF EXISTS users_verified_has_username_check;
UPDATE users SET verified = false WHERE NOT is_system;
ALTER TABLE users ADD CONSTRAINT users_verified_is_system_check
    CHECK (NOT verified OR is_system);
DROP TABLE IF EXISTS verification_grants;
ALTER TABLE users DROP COLUMN IF EXISTS verified_at;
