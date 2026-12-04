# NEXUS — License Policy & Analysis

**Дата:** 2026-11-30
**Статус:** инженерный анализ; не является юридическим заключением. Перед коммерческим запуском — проверка юристом.
**Связанные документы:** `RESEARCH.md`, `ARCHITECTURE.md`, `SECURITY.md`

---

## 1. Политика

NEXUS — продукт с закрытым исходным кодом (по крайней мере, клиенты). Поэтому:

### 1.1. Разрешено (allowlist)

| Лицензия | Условия | Примеры |
|---|---|---|
| MIT | attribution в NOTICE | `coder/websocket`, `goose`, `minio-go` |
| Apache-2.0 | attribution + NOTICE + патентная оговорка | `pgx`, `OpenMLS` (MIT), `vodozemac`, `teamgram` |
| BSD-2/3-Clause | attribution | `golang.org/x/*` |
| ISC | attribution | некоторые Go-пакеты |
| MPL-2.0 | copyleft на **файлы** библиотеки; можно линковать в закрытый продукт, изменения в MPL-файлах — публиковать | `deltachat-core` (не используем, но политика) |
| Unlicense/CC0 | допустимо | утилиты |

### 1.2. Запрещено (denylist)

| Лицензия | Почему | Примеры |
|---|---|---|
| **AGPL-3.0** | сетевое использование = раскрытие исходников производного произведения | `libsignal`, `Signal-*`, `Element X`, `SimpleX`, `Ferrite`, `Stoat` |
| **GPL-2.0/3.0** | производное произведение должно быть GPL | `Tinode`, `Jami`, Telegram-форки |
| SSPL, BUSL, Commons Clause | ограничения на коммерческое использование | некоторые БД |
| «Non-commercial», «research only» | несовместимо с продуктом | — |

### 1.3. Особые случаи

- **AGPL-сервис по сети (Chatwoot, Zammad).** Использование **немодифицированного** AGPL-сервиса как отдельного процесса, взаимодействующего по HTTP API, обычно трактуется как отдельная программа (а не производное произведение). Условия: не линковать, не копировать код, публиковать изменения самого сервиса, уведомлять пользователей. Требует юридической проверки; в MVP не используем — пишем поддержку сами.
- **MPL-2.0.** Можно использовать файлы, но изменения в них — под MPL. Держим такие библиотеки изолированно.
- **Apache-2.0 NOTICE.** Обязаны сохранять NOTICE и атрибуцию; добавляем в `NOTICE`.
- **Шрифты/иконки/изображения.** Только с лицензией, разрешающей коммерческое использование (OFL, CC0, Apache); фиксируем в `assets/LICENSES.md`.

---

## 2. Компоненты, которые используем

| Компонент | Версия | Лицензия | Использование | Обязательства |
|---|---|---|---|---|
| Go | 1.24+ | BSD-3 | рантайм | attribution |
| PostgreSQL | 17 | PostgreSQL License | БД | attribution |
| pgx/v5 | latest | MIT | драйвер | attribution |
| sqlc | latest | MIT | генерация | dev-only |
| goose | latest | MIT | миграции | attribution |
| coder/websocket | latest | MIT | WS | attribution |
| minio-go/v7 | latest | Apache-2.0 | S3 | NOTICE |
| nyaruka/phonenumbers | latest | MIT | телефоны | attribution |
| disintegration/imaging | latest | MIT | превью | attribution |
| chai2010/webp | latest | Apache-2.0 | webp | NOTICE |
| OpenMLS | 0.x | MIT | E2EE | attribution |
| vodozemac (резерв) | 0.x | Apache-2.0 | 1:1 fallback | NOTICE |
| Prometheus client_golang | latest | Apache-2.0 | метрики | NOTICE |
| OpenTelemetry Go | latest | Apache-2.0 | трассировка | NOTICE |
| Caddy | 2.x | Apache-2.0 | edge | NOTICE |
| Grafana/Loki/Prometheus | latest | AGPL-3.0 / Apache-2.0 | внутренний мониторинг | **не распространяем**, используем как сервис |
| pgBackRest | latest | MIT | бэкапы | attribution |
| restic | latest | BSD-2 | бэкапы | attribution |
| oschwald/maxminddb-golang/v2 | 2.x | ISC | чтение GeoIP-базы | attribution |

**GeoIP-база не входит в поставку.** Код умеет читать формат MaxMind, но файл
кладёт оператор, и лицензия на данные — отдельная от лицензии на код:
GeoLite2 (MaxMind) — CC BY-SA 4.0 с требованием указать источник, DB-IP Lite —
CC BY 4.0. Поэтому база не коммитится и не раздаётся вместе с приложением, а
при её использовании в интерфейсе нужна атрибуция. Без файла сервер честно
опускает строку «Местоположение», а не выдумывает город.

**Мониторинг:** Grafana — AGPL-3.0, но это внутренний инструмент, не распространяется с продуктом; использование допустимо. Не встраивать в клиент.

---

## 3. Изученные репозитории: лицензия и вердикт

| Репозиторий | Лицензия (проверено) | Вердикт |
|---|---|---|
| teamgram/teamgram-server | Apache-2.0 (`LICENSE`) | идеи; точечное переиспользование с проверкой зависимостей |
| iamxvbaba/gramsrv | Apache-2.0 (`LICENSE`) | идеи/паттерны; код не переносим (MTProto) |
| owpengram/owpengram-server | Apache-2.0 | форк gramsrv; не используем |
| loyldg/mytelegram | Apache-2.0 (`LICENSE`) | идеи CQRS; не используем |
| aykutalparslan/Telegram-Server | **AGPL-3.0-or-later** (`COPYING.txt`, `LICENSE`) | **запрещено** |
| opengram-server/opengram | **нет LICENSE-файла** | **запрещено** до выяснения |
| privchat/privchat | Apache-2.0 (`Cargo.toml`, `LICENSE`) | идеи; Rust-код не переносим |
| tinode/chat | **GPL-3.0** (`LICENSE`) | **запрещено**; идеи |
| chatmail/core (Delta Chat) | **MPL-2.0** (`Cargo.toml`) | не используем (email); политика допускает |
| snikket-im/snikket-server | Apache-2.0 (`LICENSE`) | ops-идеи; кода нет |
| stoatchat/stoatchat | **AGPL-3.0-or-later** (`LICENSE`, `crates/bonfire/Cargo.toml`) | **запрещено**; идеи |
| RocketChat/Rocket.Chat | **MIT** вне `ee/`, enterprise в `ee/` (`LICENSE`) | не используем (TS/масштаб); UX-идеи |
| savoirfairelinux/jami-daemon | **GPL-3.0** | **запрещено**; идеи |
| simplex-chat/simplex-chat | **AGPL-3.0** | **запрещено**; идеи приватности |
| matrix-org/matrix-rust-sdk | Apache-2.0 (`crates/matrix-sdk-crypto/Cargo.toml`) | не используем целиком; `vodozemac` — да |
| signalapp/libsignal | **AGPL-3.0-only** (`Cargo.toml`) | **запрещено** для закрытых клиентов |
| openmls/openmls | **MIT** (`LICENSE`) | **используем** |
| matrix-org/vodozemac | Apache-2.0 (`Cargo.toml`) | резерв |
| Nekogram/Nekogram | GPL-2.0 | **запрещено**; UX |
| forkgram/TelegramAndroid | GPL-2.0 | **запрещено**; UX |
| NextAlone/Nagram | GPL-3.0 | **запрещено**; UX |
| AyuGram/AyuGram4A | GPL-2.0 | **запрещено**; устарел |
| element-hq/element-x-ios / -android | AGPL-3.0 | **запрещено**; UX |
| signalapp/Signal-Android / -iOS | AGPL-3.0 | **запрещено**; UX |
| chatwoot/chatwoot | NOASSERTION; требует проверки (вероятно MIT + enterprise-части) | только внешний сервис, юр. проверка |
| zammad/zammad | AGPL-3.0 | только внешний сервис, юр. проверка |
| papercups-io/papercups | MIT | заброшен (2024); не используем |

---

## 4. Обязательства Apache-2.0 / MIT

1. **NOTICE-файл** в репозитории и в дистрибутиве: перечень библиотек, copyright, ссылки.
2. **Attribution** в экране «О приложении» (клиенты) и в `--version` (сервер).
3. **Патентная оговорка** Apache-2.0: не подавать патентные иски против пользователей библиотеки.
4. **Изменённые Apache-файлы** — отметить изменения.
5. **MPL-файлы** (если появятся) — публиковать изменения именно этих файлов.

Шаблон `NOTICE`:

```
NEXUS
Copyright 2026 NEXUS

This product includes software developed by third parties:
- pgx (MIT) — https://github.com/jackc/pgx
- OpenMLS (MIT) — https://github.com/openmls/openmls
- minio-go (Apache-2.0) — https://github.com/minio/minio-go
...
```

---

## 5. Проверка в CI

```yaml
# .github/workflows/license.yml
- name: Go licenses
  run: go run github.com/google/go-licenses@latest check ./... --allowed_licenses=MIT,Apache-2.0,BSD-2-Clause,BSD-3-Clause,ISC,MPL-2.0
- name: Rust licenses (FFI)
  run: cargo deny check licenses
- name: SBOM
  run: syft dir:. -o spdx-json > sbom.spdx.json
- name: Secret scan
  run: gitleaks detect --no-git
```

Правила:
- Новая зависимость без лицензии в allowlist — CI fail.
- `go.mod`/`Cargo.lock` фиксируют версии; обновление — отдельным PR с проверкой лицензии.
- Ручное ревью для зависимостей с двойной лицензией.

---

## 6. Товарные знаки и бренд

- Не использовать «Telegram», «WhatsApp», «Signal» в названии/бренде NEXUS.
- Не копировать иконки, шрифты, звуки, иллюстрации из чужих клиентов.
- Домены/username — проверить на конфликты.
- Логотип — собственная разработка, права у проекта.

---

## 7. Риски

| Риск | Митигация |
|---|---|
| Случайная AGPL-зависимость через транзитивную зависимость | `go-licenses`/`cargo-deny`, SBOM, ревью |
| Копирование кода из GPL-форков «по памяти» | правило: только идеи, не код; ревью диффов |
| Нарушение NOTICE | генерация NOTICE в CI |
| AGPL-сервис (Chatwoot) признан производным | не интегрировать в ядро; отдельный сервис; юр. проверка |
| Шрифты/иконки без прав | только OFL/CC0/Apache, фиксация |

---

## 8. Чек-лист перед релизом

- [ ] `go-licenses check` — без запрещённых.
- [ ] `cargo-deny` — без запрещённых (для OpenMLS/FFI).
- [ ] `NOTICE` сгенерирован и актуален.
- [ ] Attribution в клиентах.
- [ ] Нет кода из GPL/AGPL-репозиториев (проверка диффов).
- [ ] Юридическая проверка (особенно AGPL-сервисы, MPL).
- [ ] SBOM приложен к релизу.
