#!/usr/bin/env bash
# Nightly PostgreSQL backup for the production stack.
#
# Install:
#   install -m 755 deploy/scripts/backup.sh /usr/local/bin/nexus-backup
#   echo '15 4 * * * root /usr/local/bin/nexus-backup >> /var/log/nexus-backup.log 2>&1' \
#     > /etc/cron.d/nexus-backup
#
# Restore:
#   docker compose -f /opt/nexus/repo/deploy/docker/compose.prod.yml stop api
#   docker exec -i nexus-postgres-1 pg_restore -U nexus -d nexus --clean --if-exists \
#     < /var/backups/nexus/nexus-<timestamp>.dump
#   docker compose ... start api
set -euo pipefail

BACKUP_DIR="${BACKUP_DIR:-/var/backups/nexus}"
KEEP_DAYS="${KEEP_DAYS:-14}"
CONTAINER="${CONTAINER:-nexus-postgres-1}"
DB_USER="${DB_USER:-nexus}"
DB_NAME="${DB_NAME:-nexus}"

mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"

ts="$(date -u +%Y%m%dT%H%M%SZ)"
out="$BACKUP_DIR/nexus-$ts.dump"

# -Fc keeps the dump compressed and restorable table-by-table with pg_restore.
docker exec "$CONTAINER" pg_dump -U "$DB_USER" -d "$DB_NAME" -Fc > "$out.part"
mv "$out.part" "$out"

# A dump that cannot be listed is not a backup.
docker exec -i "$CONTAINER" pg_restore -l >/dev/null < "$out"

find "$BACKUP_DIR" -name 'nexus-*.dump' -type f -mtime "+$KEEP_DAYS" -delete

echo "$(date -u +%FT%TZ) ok $out $(du -h "$out" | cut -f1)"
