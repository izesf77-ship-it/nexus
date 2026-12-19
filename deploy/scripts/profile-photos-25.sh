#!/usr/bin/env bash
# One-time deployment for the existing /opt/nexus Docker Compose installation.
set -euo pipefail
umask 077
cd /opt/nexus/repo
fail() { printf '%s\n' "$*" >&2; exit 1; }
rev=$(git rev-parse HEAD)
base=e203360b7b028b7404a64f87f07434162dae5930
url=https://nexus.valhalla.zoomix-one.ru
[[ -z $(git status --porcelain) ]] || fail 'Есть локальные изменения. Сначала проверьте их.'
[[ -r /opt/nexus/.env && -f migrations/0025_profile_photos.sql ]] || fail 'Проверьте каталог проекта и .env.'
git diff --quiet 9eeb14d854f1a95a9108b75ec4833e63beabcac6 HEAD -- internal cmd migrations deploy/docker go.mod go.sum || fail 'Код сервера отличается от проверенного.'
api=nexus-api-1
pg=nexus-postgres-1
[[ $(docker inspect -f '{{.State.Running}}' "$api") == true && $(docker inspect -f '{{.State.Running}}' "$pg") == true ]] || fail 'Проверьте контейнеры API и PostgreSQL.'
files=$(docker inspect -f '{{ index .Config.Labels "com.docker.compose.project.config_files" }}' "$api")
compose=(docker compose --env-file /opt/nexus/.env)
case "$files" in
    "$PWD/deploy/docker/compose.prod.yml"|"$PWD/deploy/docker/compose.prod.yml,$PWD/deploy/docker/compose.fcm.yml") ;;
    *) fail 'Неизвестный набор файлов Compose. Проверьте конфигурацию вручную.' ;;
esac
IFS=, read -ra paths <<< "$files"
for path in "${paths[@]}"; do compose+=(-f "$path"); done
[[ $("${compose[@]}" ps -q api) == "$(docker inspect -f '{{.Id}}' "$api")" ]] || fail 'Другая конфигурация Compose.'
schema() {
    docker exec "$pg" sh -ec 'psql -XAt -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "SELECT max(version_id) FROM (SELECT DISTINCT ON (version_id) version_id, is_applied FROM goose_db_version ORDER BY version_id, id DESC) v WHERE is_applied"'
}
version() {
    curl -fsS --max-time 8 "$url/version" | python3 -c 'import json,sys; print(json.load(sys.stdin)["version"])'
}
[[ $(version) == "$base" && $(schema) == 24 ]] || fail 'Ожидались API e203360 и схема 24. Повторный запуск или другая версия.'
stamp=$(date -u +%Y%m%dT%H%M%SZ)
out=/var/backups/nexus/gallery-$stamp
mkdir -p "$out"
chmod 700 "$out"
old="nexus-api:before-gallery-$stamp"
docker image tag "$(docker inspect -f '{{.Image}}' "$api")" "$old"
printf '%s\n' "$old" > "$out/previous-image.txt"
printf 'Резервная копия %s, предыдущий образ %s\n' "$out" "$old"
# Only committed files enter the build context, never the host .env or local secrets.
git archive "$rev" | docker build -f deploy/docker/Dockerfile --build-arg VERSION="$rev" -t "nexus-api:$rev" -
docker image tag "nexus-api:$rev" nexus-migrate:latest
# Freeze writes while making a consistent copy. Restart the old API on pre-switch errors.
resume=1
trap 'if [[ $resume == 1 ]]; then docker start "$api" >/dev/null || true; fi' EXIT
docker stop "$api" >/dev/null
docker exec "$pg" sh -ec 'pg_dump -Fc -U "$POSTGRES_USER" -d "$POSTGRES_DB"' > "$out/database.dump"
docker exec -i "$pg" pg_restore -l < "$out/database.dump" >/dev/null
docker cp "$api:/data/blobs/." - > "$out/blobs.tar"
tar -tf "$out/blobs.tar" >/dev/null
(cd "$out" && sha256sum database.dump blobs.tar > SHA256SUMS)
"${compose[@]}" run --rm --no-deps migrate
[[ $(schema) == 25 ]] || fail 'Схема после миграции отличается от 25.'
docker image tag "nexus-api:$rev" nexus-api:latest
resume=0
"${compose[@]}" up -d --no-deps --no-build --force-recreate api
for attempt in {1..20}; do
    if curl -fsS --max-time 5 "$url/healthz" >/dev/null &&
       curl -fsS --max-time 5 "$url/readyz" >/dev/null &&
       [[ $(version) == "$rev" ]] &&
       [[ $(curl -sS -o /dev/null -w '%{http_code}' --max-time 5 "$url/v1/users/me/photos") == 401 ]]; then
        printf 'Готово. API %s, схема Goose 25, маршрут галереи требует авторизации.\n' "$rev"
        exit 0
    fi
    sleep 3
done
fail "Проверка API не прошла. Проверьте журналы API. Резервная копия в $out. Не откатывайте БД автоматически."
