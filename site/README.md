# nexus.valhalla.zoomix-one.ru

Статический сайт проекта: лендинг, политика конфиденциальности и условия.
Собирается без сборщика — это обычные HTML/CSS/JS, которые отдаёт Caddy.

## Что где лежит

| Путь | Назначение |
|---|---|
| `index.html` | лендинг: продукт, безопасность, компания, документы, загрузка APK, FAQ |
| `u.html` | страница-приглашение `/u/<username>`: QR, ссылка, кнопки «Открыть» и «Скачать» |
| `security.html` | архитектура, модель угроз, отпечаток подписи |
| `changelog.html` | история публичных версий |
| `privacy.html` | политика конфиденциальности |
| `terms.html` | условия использования |
| `.well-known/assetlinks.json` | App Links: пакет и SHA-256 релизного сертификата |
| `assets/js/qr.js` | QR-генератор для страницы-приглашения (без внешних сервисов) |
| `404.html` | страница ошибки (Caddy отдаёт её через `handle_errors`) |
| `assets/shots/*.webp` | скриншоты приложения 780×1688 |
| `assets/fonts/*.woff2` | Inter, подмножества cyrillic / latin / latin-ext |
| `download/` | APK и `version.json`; сам APK в git не хранится |

## Обновление

```bash
scripts/deploy-site.sh --latest          # свежий APK из GitHub Actions + сайт
scripts/deploy-site.sh --apk build.apk   # конкретный файл
scripts/deploy-site.sh                   # только правки вёрстки
```

Скрипт пересчитывает `version.json` из фактического APK, заливает каталог в
`/srv/nexus-site` на VPS и перезагружает Caddy. Размер и SHA-256 на странице
поэтому всегда совпадают с файлом, который скачивает пользователь.

## Ссылки-приглашения

`/u/<username>` отдаётся Caddy как `/u.html` (правило `@invite` в
`deploy/docker/Caddyfile`), имя читает JS. На Android ссылку перехватывают
App Links после проверки `/.well-known/assetlinks.json`; на iOS работает схема
`nexus://u/<username>`, а Universal Links включаются скриптом
`scripts/make-app-association.sh` после появления Apple Team ID.

## Локальный просмотр

```bash
python3 -m http.server -d site 8088
```

## Скриншоты

Сняты с макета экранов приложения в Chromium при `deviceScaleFactor: 3`,
затем уменьшены до 780×1688 и сохранены в WebP. Источник — те же размеры,
цвета и тексты, что в `Sources/NexusAndroid/Theme.swift` и экранах чатов.
