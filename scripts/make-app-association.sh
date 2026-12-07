#!/usr/bin/env bash
# Собирает apple-app-site-association для Universal Links.
#
# Пока приложение не подписано командой Apple, файл бессмысленен: iOS сверяет
# appID вида <TEAM_ID>.<BUNDLE_ID> с подписью установленного приложения. Поэтому
# скрипт запускается только при наличии NEXUS_APPLE_TEAM_ID и кладёт результат
# в site/.well-known/.
#
#   NEXUS_APPLE_TEAM_ID=ABCDE12345 scripts/make-app-association.sh
#
# После этого ссылки https://<домен>/u/<username> открывают приложение сразу,
# без страницы-прослойки. До этого работает схема nexus://u/<username>.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEAM="${NEXUS_APPLE_TEAM_ID:-}"
BUNDLE="${NEXUS_IOS_BUNDLE_ID:-com.nexus.messenger}"
DOMAIN="${NEXUS_DOMAIN:-nexus.valhalla.zoomix-one.ru}"

if [[ -z "$TEAM" ]]; then
  echo "error: NEXUS_APPLE_TEAM_ID не задан — Universal Links без него не работают" >&2
  exit 1
fi

mkdir -p "$ROOT/site/.well-known"
cat > "$ROOT/site/.well-known/apple-app-site-association" <<JSON
{
  "applinks": {
    "details": [
      {
        "appIDs": ["${TEAM}.${BUNDLE}"],
        "components": [
          { "/": "/u/*", "comment": "Ссылка-приглашение открывает чат" }
        ]
      }
    ]
  }
}
JSON

echo "==> site/.well-known/apple-app-site-association"
echo "    appID: ${TEAM}.${BUNDLE}"
echo "    домен: ${DOMAIN}"
echo
echo "Не забудьте добавить в ios/project.yml:"
echo "    entitlements:"
echo "      com.apple.developer.associated-domains: [applinks:${DOMAIN}]"
