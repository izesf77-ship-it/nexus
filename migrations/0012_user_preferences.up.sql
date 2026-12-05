-- +goose Up
-- Оформление, которое человек выбрал, принадлежит аккаунту, а не телефону.
-- Сервер хранит пакет темы как непрозрачный JSON: он не рисует интерфейс и
-- не должен знать, что такое радиус пузыря. Ограничения — размер и форма,
-- а не схема, чтобы новые версии клиента не требовали миграции.
CREATE TABLE IF NOT EXISTS user_preferences (
    user_id    uuid PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
    appearance jsonb NOT NULL,
    updated_at timestamptz NOT NULL DEFAULT now()
);

-- +goose Down
DROP TABLE IF EXISTS user_preferences;
