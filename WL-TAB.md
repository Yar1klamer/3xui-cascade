# Опциональная вкладка «Белые списки» (White Lists)

`3xui-cascade` по умолчанию ставит официальную `3x-ui`. Ничего в установщике не меняется: вкладка WL — **полностью опциональный** слой, который можно добавить на уже работающую панель (в любом режиме: `standalone`, `exit`, `entry`, `patch`).

## Откуда берётся вкладка

- **Публичный репозиторий панели (форк upstream):** <https://github.com/Yar1klamer/3x-ui> — форк `MHSanaei/3x-ui` (ветка `main`, база v3.12.0 + коммиты WL-вкладки): исходники, патч `patches/wl-tab.patch`, `WL-TAB.md`, `BUILD.md`, нейтральные скриншоты и инструкция по сборке.
- **Публичный WL-чекер:** <https://github.com/Yar1klamer/wl-checker> — генератор JSON-статусов, которые читает вкладка.

Вкладка **редактируемая**: показывает серверы из JSON-файлов, которые подкладывают внешние чекеры (или сам `wl-checker`), и позволяет из панели настраивать источники/чекеры, параметры `wl-checker`, пресеты приоритета, WL-тумблеры пользователей и статистику. Она не управляет Xray/клиентами и не заменяет штатные механизмы `3x-ui`.

## Файлы в каталоге состояния

Каталог по умолчанию — `/var/lib/wl-sub` (переопределяется переменной окружения `XUI_WL_STATUS_DIR` в systemd drop-in для `x-ui`):

| Файл | Назначение |
| :--- | :--- |
| `wl_status.json` | Свежий локальный статус (основной источник) |
| `wl_remote_status.json` | Удалённый/резервный статус (второй источник) |
| `wl_freshness.json` | Метки свежести источников |
| `panel-settings.json` | Настройки WL из панели: источники, пресеты, WL по пользователям (пишет `x-ui`) |
| `checker_config.json` | Конфигурация `wl-checker`, которую он читает из своего `state_dir` (пишет `x-ui`) |
| `wl-usage.json` | Статистика запросов подписки: `subId`, IP/UA, WL, пресет, число WL-серверов (пишет `x-ui`) |

Форматы и примеры описаны в репозитории чекера (`docs/schemas/`) и в `WL-TAB.md` панели. В публичной документации используются только синтетические данные (RFC 5737, фиктивные UUID).

### Свой каталог статусов

```bash
sudo systemctl edit x-ui
```

```ini
[Service]
Environment=XUI_WL_STATUS_DIR=/opt/wl-status
```

```bash
sudo systemctl daemon-reload
sudo systemctl restart x-ui
```

Процессу `x-ui` нужны чтение статусов и запись `panel-settings.json`, `checker_config.json`, `wl-usage.json` в этом каталоге; `wl-checker` читает `checker_config.json` и пишет статусы. Права лучше выдать группе сервиса. Ошибки/отсутствие файлов не ломают панель — вкладка покажет пустое состояние.

## Установка готового бинарника

Бинарник форка в git не хранится: соберите его по `WL-TAB.md` из репозитория панели (Node + Go с CGO) или возьмите из GitHub Release, если он опубликован.

Безопасная замена с бэкапом, проверкой и автоматическим откатом:

```bash
# Локальный файл
sudo ./scripts/install-wl-tab.sh --binary /path/to/x-ui-wl

# Или по URL с обязательной проверкой SHA-256
sudo ./scripts/install-wl-tab.sh \
  --url https://example.com/releases/x-ui-wl-linux-amd64 \
  --sha256 <hex>
```

Скрипт:

1. проверяет root, наличие установленной `3x-ui` и ELF-бинарника с маркером WL-вкладки;
2. делает бэкап текущего `/usr/local/x-ui/x-ui` в `/root/cascade-backups/wl-tab-<UTC>/` (бинарник + sha256 + unit);
3. ставит новый бинарник, перезапускает `x-ui` и ждёт восстановления HTTP-ответа панели на локальном порту;
4. при неудаче автоматически возвращает прежний бинарник и перезапускает сервис.

Ручной откат:

```bash
sudo ./scripts/install-wl-tab.sh --rollback /root/cascade-backups/wl-tab-<UTC>
```

## Проверка после установки

```bash
systemctl is-active x-ui
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:2053/
```

Дальше войдите в панель: в боковом меню появится пункт **«Белые списки»** (`/<webBasePath>/panel/wl`). API: `GET /<webBasePath>/panel/api/wl/servers` и `POST /<webBasePath>/panel/api/wl/settings` (без авторизации `401`, после входа — `200` и `success: true`).

## Важные предупреждения

- **`x-ui update` перезапишет кастомный бинарник** официальной сборкой, и вкладка исчезнет. После каждого обновления панели повторяйте установку из бэкапа/релиза.
- Вкладка не заменяет обновления `3x-ui` и не патчит upstream-файлы на диске: это отдельная сборка бинарника.
- Ограничения: панель не запускает `wl-checker` и не публикует WL; WL добавляются только в основную подписку `/sub/<subId>` (base64/loon), JSON/Clash-эндпоинты не меняются; лимит размера читаемых JSON — 8 MiB; панель пишет только `panel-settings.json`, `checker_config.json` и `wl-usage.json`, не меняя БД и конфиг Xray.
- Если вы обновляете upstream-код панели, переносите изменения вкладки через `patches/wl-tab.patch` из <https://github.com/Yar1klamer/3x-ui> и пересобирайте бинарник.

## Совместная схема

```text
wl-checker (cron/systemd timer) ──► JSON-статусы в /var/lib/wl-sub (или XUI_WL_STATUS_DIR)
                                             │
3xui-cascade (3x-ui + Xray + nginx) ──► x-ui с опциональной WL-вкладкой ──► GET/POST /panel/api/wl/...
                                             │
                                      панель: вкладка «Белые списки»
```

Установщик `3xui-cascade` и его режимы (`standalone`, `exit`, `entry`, `patch`) работают без WL-вкладки и не требуют новых зависимостей.
