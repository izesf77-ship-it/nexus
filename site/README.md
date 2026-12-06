# nexus.valhalla.zoomix-one.ru

Статический сайт проекта: лендинг, политика конфиденциальности и условия.
Собирается без сборщика — это обычные HTML/CSS/JS, которые отдаёт Caddy.

## Что где лежит

| Путь | Назначение |
|---|---|
| `index.html` | лендинг: возможности, безопасность, скриншоты, загрузка APK, FAQ |
| `privacy.html` | политика конфиденциальности |
| `terms.html` | условия использования |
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

## Локальный просмотр

```bash
python3 -m http.server -d site 8088
```

## Скриншоты

Сняты с макета экранов приложения в Chromium при `deviceScaleFactor: 3`,
затем уменьшены до 780×1688 и сохранены в WebP. Источник — те же размеры,
цвета и тексты, что в `Sources/NexusAndroid/Theme.swift` и экранах чатов.
