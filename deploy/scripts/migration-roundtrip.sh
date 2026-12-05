#!/usr/bin/env bash
# Exercises the down half of the newest migration on a database that has
# already used the feature.
#
# A rollback is the worst moment to discover that `goose down` does not run:
# on 2026-12-05 the down section of 0011 restored the old chats_type_check
# while a chat with type = 'system' still existed, so every rollback after the
# first login would have failed with "check constraint is violated by some
# row". An empty database cannot catch that, which is why this script seeds
# the row the migration is about before rolling back.
#
# Usage: NEXUS_DATABASE_URL=postgres://... ./deploy/scripts/migration-roundtrip.sh
set -euo pipefail

: "${NEXUS_DATABASE_URL:?NEXUS_DATABASE_URL is required}"
MIGRATIONS="${MIGRATIONS:-migrations}"
GOOSE="${GOOSE:-goose}"

# 26 characters from the Crockford alphabet, the shape chats_id_check wants.
SYSTEM_CHAT_ID="01JZZZZZZZZZZZZZZZZZZZZZZZ"
SYSTEM_USER_ID="00000000000000000000000000"

if ! command -v psql >/dev/null 2>&1; then
    echo "psql is required; install postgresql-client" >&2
    exit 1
fi

q() { psql "$NEXUS_DATABASE_URL" -X -A -t -v ON_ERROR_STOP=1 -c "$1"; }

"$GOOSE" -dir "$MIGRATIONS" postgres "$NEXUS_DATABASE_URL" up >/dev/null
BEFORE="$(q 'select max(version_id) from goose_db_version')"
echo "schema version: $BEFORE"

if [ "$BEFORE" -lt 1 ]; then
    echo "nothing to roll back" >&2
    exit 1
fi

# The row that makes the down migration interesting: a system chat owned by
# the official account. Inserting it for the account itself keeps the fixture
# to two statements and needs no extra user.
q "insert into chats (id, type, title, created_by, encryption)
   values ('$SYSTEM_CHAT_ID', 'system', 'NEXUS', '$SYSTEM_USER_ID', 'none')
   on conflict (id) do nothing" >/dev/null
q "insert into system_chats (chat_id, user_id)
   values ('$SYSTEM_CHAT_ID', '$SYSTEM_USER_ID')
   on conflict (chat_id) do nothing" >/dev/null
echo "seeded a system chat: $SYSTEM_CHAT_ID"

# 0011 is the migration this script is about. Newer migrations (0012
# preferences, 0013 upload assembling) have to come down first, so roll back
# to 0010 explicitly instead of assuming 0011 is the newest one.
DOWN_TO="${DOWN_TO:-10}"
"$GOOSE" -dir "$MIGRATIONS" postgres "$NEXUS_DATABASE_URL" down-to "$DOWN_TO" >/dev/null
AFTER="$(q 'select max(version_id) from goose_db_version')"
[ "$AFTER" -eq "$DOWN_TO" ] || {
    echo "down left the schema at $AFTER, expected $DOWN_TO" >&2
    exit 1
}

LEFT="$(q "select count(*) from chats where type = 'system'")"
[ "$LEFT" -eq 0 ] || {
    echo "down left $LEFT system chats behind" >&2
    exit 1
}

GONE="$(q "select count(*) from information_schema.tables where table_name = 'system_chats'")"
[ "$GONE" -eq 0 ] || {
    echo "down left the system_chats table behind" >&2
    exit 1
}
echo "down: schema $AFTER, no system chats, no system_chats table"

"$GOOSE" -dir "$MIGRATIONS" postgres "$NEXUS_DATABASE_URL" up >/dev/null
RESTORED="$(q 'select max(version_id) from goose_db_version')"
[ "$RESTORED" -eq "$BEFORE" ] || {
    echo "up after down left the schema at $RESTORED, expected $BEFORE" >&2
    exit 1
}

ACCOUNT="$(q "select count(*) from users where id = '$SYSTEM_USER_ID' and is_system and verified")"
[ "$ACCOUNT" -eq 1 ] || {
    echo "up after down did not restore the official account" >&2
    exit 1
}
echo "up: schema $RESTORED, official account restored"
