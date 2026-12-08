-- +goose Up
-- Одна галочка — один журнал.
--
-- До этой миграции у людей было два независимых источника знака:
-- `users.verified` (миграция 0017, журнал `verification_grants`) и
-- `feed_verifications` (миграция 0014, публичная лента). Человек, которого
-- подтвердили в ленте, получал галочку в посте, но не в чате и не в профиле.
-- Это не косметическая разница: один и тот же аккаунт выглядел подтверждённым
-- в одном экране и неподтверждённым в другом.
--
-- Переносим активные и отозванные записи людей в общий журнал. Каналы
-- остаются в `feed_verifications`: у канала нет аккаунта в чате, и его знак
-- живёт только в ленте.

INSERT INTO verification_grants (user_id, granted_by, note, granted_at)
SELECT v.subject_id,
       'migration-0018',
       'перенос из feed_verifications'
           || CASE WHEN btrim(v.label) <> '' THEN ': ' || v.label ELSE '' END,
       v.granted_at
FROM feed_verifications v
JOIN users u ON u.id = v.subject_id
WHERE v.subject_type = 'user'
  AND v.revoked_at IS NULL
  AND NOT EXISTS (
      SELECT 1 FROM verification_grants g
      WHERE g.user_id = v.subject_id AND g.revoked_at IS NULL
  );

-- Отозванные записи сохраняем как историю: по ним видно, что галочка была и
-- когда её сняли. Активных дублей здесь быть не может — частичный уникальный
-- индекс касается только строк с revoked_at IS NULL.
INSERT INTO verification_grants (user_id, granted_by, note, granted_at, revoked_at, revoked_by)
SELECT v.subject_id,
       'migration-0018',
       'перенос из feed_verifications'
           || CASE WHEN btrim(v.label) <> '' THEN ': ' || v.label ELSE '' END,
       v.granted_at,
       v.revoked_at,
       'migration-0018'
FROM feed_verifications v
JOIN users u ON u.id = v.subject_id
WHERE v.subject_type = 'user'
  AND v.revoked_at IS NOT NULL
  AND NOT EXISTS (
      SELECT 1 FROM verification_grants g
      WHERE g.user_id = v.subject_id AND g.granted_at = v.granted_at
  );

-- Триггер 0017 сам ставит verified_at = now(), а нам нужна дата исходной
-- выдачи: она объясняет, с какого момента человек был подтверждён.
UPDATE users u
   SET verified = true
 WHERE NOT u.verified
   AND EXISTS (SELECT 1 FROM verification_grants g
               WHERE g.user_id = u.id AND g.revoked_at IS NULL);

UPDATE users u
   SET verified_at = g.granted_at
  FROM verification_grants g
 WHERE g.user_id = u.id
   AND g.revoked_at IS NULL
   AND g.granted_by = 'migration-0018'
   AND u.verified;

DELETE FROM feed_verifications WHERE subject_type = 'user';

-- +goose Down
INSERT INTO feed_verifications (subject_type, subject_id, label, granted_at)
SELECT 'user', g.user_id, '', g.granted_at
FROM verification_grants g
WHERE g.revoked_at IS NULL AND g.granted_by = 'migration-0018'
ON CONFLICT DO NOTHING;
