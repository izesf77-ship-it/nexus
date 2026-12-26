# Подключение push-уведомлений NEXUS

## Android

1. В [GitHub Actions Secrets](https://github.com/izesf77-ship-it/nexus/settings/secrets/actions) создайте или обновите секрет репозитория `ANDROID_GOOGLE_SERVICES_JSON`. Вставьте весь текст клиентского `google-services.json` без Base64. Проект — `nexus-ecdba`, пакет — `com.nexus.messenger.android`.
2. В [Actions → android-apk](https://github.com/izesf77-ship-it/nexus/actions/workflows/android-apk.yml) нажмите **Run workflow**. Выберите ветку `codex/fcm-owner-setup` и оставьте **Require Firebase configuration** включённым. Сборка 53 проверяет конфигурацию до запуска Gradle. Для запуска через CLI из репозитория:
   ```bash
   gh workflow run android-apk.yml --ref codex/fcm-owner-setup -f require_fcm=true
   ```
3. После успешной сборки скачайте артефакт nexus-android-apk и установите ARM64 APK на телефон с Google Play Services.

## VPS — только для владельца или CI

В Google Cloud у сервисного аккаунта nexus-push удалите отправленный в чат ключ и создайте новый JSON. Проверьте роль Firebase Cloud Messaging API Admin. Сохраните ключ вне Git, не добавляйте его в Android или GitHub Actions. Передайте его по SSH с доверенного ПК в /root/new-fcm.json на VPS. Перенесите туда же открытый скрипт Android/scripts/check-firebase.py из этой ветки в /root/check-firebase.py.

На VPS оставьте текущую версию сервера. Для коммита 8825f97 файл compose.fcm.yml уже есть. Команды для первой установки предполагают стандартный путь проекта, контейнер nexus-api-1 и Docker без переназначения UID. Команды выполняйте от root. Если на сервере есть дополнительные Compose-файлы, сохраните их в исходном порядке перед compose.fcm.yml. Пересоздание API кратковременно прерывает соединения.

```bash
set -e
cd /opt/nexus/repo
test -f deploy/docker/compose.fcm.yml
test ! -e /etc/nexus/nexus-fcm.json
chmod 600 /root/new-fcm.json
python3 /root/check-firebase.py server /root/new-fcm.json
test "$(docker inspect -f '{{.Config.User}}' nexus-api-1)" = nonroot:nonroot
image=$(docker inspect -f '{{.Config.Image}}' nexus-api-1)
test "${image%:latest}" = nexus-api
test "$(docker image inspect -f '{{.Id}}' nexus-api)" = "$(docker inspect -f '{{.Image}}' nexus-api-1)"
test "$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.config_files"}}' nexus-api-1)" = "$PWD/deploy/docker/compose.prod.yml"
install -d -m 700 /etc/nexus
install -m 400 -o 65532 -g 65532 /root/new-fcm.json /etc/nexus/nexus-fcm.json
export NEXUS_FCM_HOST_PATH=/etc/nexus/nexus-fcm.json
docker compose --env-file /opt/nexus/.env -f deploy/docker/compose.prod.yml -f deploy/docker/compose.fcm.yml config -q
docker compose --env-file /opt/nexus/.env -f deploy/docker/compose.prod.yml -f deploy/docker/compose.fcm.yml up -d --no-deps --no-build --force-recreate api
```

Если проверка прервала команды, сверьте пути, имя образа и пользователя с установленной конфигурацией. После запуска проверьте API:

```bash
docker logs --since 5m nexus-api-1 2>&1 | grep -F 'FCM push enabled'
curl -fsS https://nexus.valhalla.zoomix-one.ru/healthz
curl -fsS https://nexus.valhalla.zoomix-one.ru/readyz
```

Ожидается проект nexus-ecdba и HTTP 200 на обоих маршрутах. После успешной проверки удалите временную копию ключа из /root, сохраните строку NEXUS_FCM_HOST_PATH=/etc/nexus/nexus-fcm.json в /opt/nexus/.env и добавьте второй флаг -f deploy/docker/compose.fcm.yml в каждую следующую команду деплоя API. Иначе следующая пересборка может отключить FCM.

Откат к исходной конфигурации без FCM для стандартного стека:

```bash
cd /opt/nexus/repo
docker compose --env-file /opt/nexus/.env -f deploy/docker/compose.prod.yml up -d --no-deps --no-build --force-recreate api
```

Миграции и перезапуск других контейнеров не нужны. Для проверки доставки откройте Настройки → Push-уведомления на телефоне, разрешите уведомления, сверните приложение и отправьте сообщение со второго аккаунта. Проверьте получение и открытие уведомления. Отдельно проверьте входящий звонок. Лог FCM push enabled подтверждает загрузку конфигурации, но не доставку.
