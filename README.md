# 3xui-cascade

Автоматизированный стек развёртывания и сопровождения VPN на базе **MHSanaei/3x-ui (v3.x / v3.12.0+)**, **Xray-core** и чистого **nginx (:443, TLS 1.2/1.3, HTTP/2)** с транспортом **VLESS + XHTTP** через Unix Domain Socket (UDS).

Поддерживает как **одиночный сервер** (`standalone`), так и **двухзвенный каскад РФ → Зарубеж** (`exit` + `entry`) с балансировкой резервных выходов (`observatory` + `leastPing`) и неразрушающую починку существующей установки (`patch`).

---

## Почему так устроено

Классические шаблоны часто смешивают на одном порту `:443` прослойку `nginx stream` (`ssl_preread`), `REALITY` с собственным доменом и старые транспорты (`WS`, `gRPC`, `Trojan`). На практике это приводит к конфликтам рукопожатий (`unexpected ccs message`), предупреждениям Xray и лишним сигнатурам.

`3xui-cascade` использует другую архитектуру:

- **Нативный TLS-стек `nginx` на `:443` (`TLS 1.2 + TLS 1.3`, `HTTP/2`)** без `stream`, `ssl_preread` и без `REALITY` на своих доменах.
- **VLESS + XHTTP через Unix-сокет (`/dev/shm/uds2023.sock`)** с `mode: auto`, `xPaddingBytes: "100-1000"`, `xmux` в лимитах `nginx` (`600-900` запросов / `1800-3000` с) и `access_log off`.
- **Отпечаток `fp=firefox` по умолчанию** на клиентских подписках и каскадном мосте (меньше попаданий под фильтрацию `fp=chrome` на мобильных операторах и ТСПУ).
- **Работа с `3x-ui v3.x` строго через официальный API + временный Bearer-токен** (`x-ui setting -getApiToken -tokenName ... -tokenScope admin`), чтобы синхронно обновлялись нормализованные таблицы БД (`inbounds`, `clients`, `client_inbounds`, `client_traffics`, `hosts`) и автогенерация подписок (`Base64`, `Clash/Mihomo`, `Xray JSON`).
- **Многостраничный маскировочный сайт** (или зеркало указанного сайта через `--clone-url`), автоматически создаваемый вместо одностраничных заглушек «Under Maintenance».

---

## Схема трафика

```text
                       [Режим standalone]
[Клиенты] ──(VLESS+XHTTP+TLS, h2, fp=firefox)──► [nginx :443] ─► UDS ─► [Xray] ─► Интернет

                       [Режим каскада: entry -> exit]
[Клиенты] ──(VLESS+XHTTP+TLS, h2, fp=firefox)──► [РФ-VPS (entry)] nginx :443 ─► UDS ─► Xray
                                                        │
                     ┌──────────────────────────────────┴──────────────────────────────────┐
                     ▼                                                                     ▼
        [РФ-сайты и сервисы]                                                    [Зарубежный трафик]
     geosite:ru / geoip:ru / *.ru / *.su / *.рф                        observatory + leastPing (out-balancer)
                     │                                                                     │
                     ▼                                             ┌───────────────────────┴───────────────────────┐
                  direct                                           ▼                                               ▼
                                                        [exit-primary: Exit-1]                          [exit-backup: Exit-2]
                                                    VLESS+XHTTP+TLS (fp=firefox)                   (добавляется через add-exit.sh)
```

---

## Структура репозитория

```text
3xui-cascade/
├── install.sh                 # Главный установщик (интерактивный мастер + CLI-флаги)
├── lib/
│   ├── common.sh              # Проверки, DNS/IPv4/UUID/SSH-порт, бэкапы
│   ├── system.sh              # Пакеты, sysctl (BBR), UFW, установка 3x-ui, geodata, Certbot
│   ├── nginx.sh               # Чистый HTTP/2 + TLS 1.2/1.3 конфиг nginx без stream
│   ├── xui_api.py             # Клиент официального REST API 3x-ui v3.x + шаблоны Xray
│   └── xui_provision.py       # Идемпотентный провижининг настроек, инбаундов, hosts и маршрутов
├── WL-TAB.md                  # Опциональная вкладка «Белые списки»: ссылки, установка, откат
├── scripts/
│   ├── install-wl-tab.sh      # Опциональная установка/откат WL-вкладки на готовую 3x-ui (бэкап + healthcheck)
│   ├── fake-site.sh           # Генератор многостраничного сайта-заглушки / зеркало (--clone-url)
│   ├── add-exit.sh            # Добавление резервного зарубежного exit-узла в out-balancer
│   ├── add-client.sh          # Создание клиента через API с выдачей ссылки подписки
│   ├── doctor.sh              # Аудит сервисов, TLS/HTTP2, UDS, sniffing, маршрутов, UFW и BBR
│   └── backup.sh              # Полный архивный бэкап и восстановление (БД, nginx, LE, сайт, UFW)
└── tests/
    └── test_cascade.py        # Офлайн-автотесты маршрутизации, парсинга токена и mock API 3x-ui
```

---

## Быстрый старт

Клонируйте репозиторий на сервер (`Ubuntu 22.04 / 24.04 / 26.04` или `Debian 12+`, от `root`):

```bash
git clone https://github.com/Yar1klamer/3xui-cascade.git
cd 3xui-cascade
chmod +x install.sh scripts/*.sh
```

Запуск без флагов откроет интерактивный мастер выбора режима:

```bash
sudo ./install.sh
```

### Вариант 1: Одиночный сервер (`standalone`)

Для одного зарубежного VPS без каскада:

```bash
sudo ./install.sh \
  --mode standalone \
  --domain node.example.com \
  --email admin@example.com
```

### Вариант 2: Каскад «РФ-вход (`entry`) → Зарубежный выход (`exit`)»

**Шаг 1.** Сначала на зарубежном VPS:

```bash
sudo ./install.sh \
  --mode exit \
  --domain nl.example.com \
  --email admin@example.com
```

В конце скрипт выведет готовые значения `XHTTP Path` и `Client UUID` (мостовой учётной записи `ru-bridge`) и подскажет точную команду для российского сервера.

**Шаг 2.** Затем на российском VPS:

```bash
sudo ./install.sh \
  --mode entry \
  --domain ru.example.com \
  --email admin@example.com \
  --exit-domain nl.example.com \
  --exit-path /<XHTTP_PATH_С_EXIT> \
  --exit-uuid <UUID_С_EXIT>
```

### Вариант 3: Неразрушающая починка существующей `3x-ui` (`patch`)

Приводит в порядок уже работающий сервер без потери существующих клиентов и подписок:
- включает `sniffing: true` на всех активных инбаундах;
- очищает `sockopt` на Unix-сокете;
- переносит старые `WS`/`gRPC`-инбаунды с `0.0.0.0` на `127.0.0.1` и автоматически переносит их за чистый `nginx :443` без `stream`/`ssl_preread`;
- синхронизирует `inboundTag` в `xrayTemplateConfig` с реальными тегами инбаундов;
- при необходимости обновляет `fp` в `hosts` и заменяет одностраничную заглушку «Under Maintenance».

```bash
sudo ./install.sh \
  --mode patch \
  --domain ru.example.com \
  --email admin@example.com \
  --panel-access path
```

---

## Управление и эксплуатация

### Добавление резервного зарубежного VPS (вторая AS)

После настройки второго сервера в другой стране/AS (`--mode exit`) подключите его на РФ-узле в `observatory` + `out-balancer`:

```bash
sudo ./scripts/add-exit.sh \
  --tag exit-fi \
  --domain fi.example.com \
  --path /<XHTTP_PATH_С_EXIT2> \
  --uuid <UUID_С_EXIT2>
```

Если основной выход пропадёт или будет заблокирован, Xray автоматически переведёт клиентов на резерв в течение ~30 секунд.

### Добавление пользователей

```bash
sudo ./scripts/add-client.sh --name alice --gb 100 --days 30 --limit-ip 3
```

Скрипт создаст клиента через `/panel/api/clients/add` и сразу напечатает готовую ссылку подписки (`Base64`, `Clash/Mihomo`, `Xray JSON` работают на одном URL по User-Agent).

### Генерация или клонирование сайта-заглушки

```bash
# Встроенный многостраничный сайт (темы: it-services | cloud-saas | blog; языки: ru | en)
sudo ./scripts/fake-site.sh --domain ru.example.com --theme cloud-saas --lang ru

# Либо зеркалирование лёгкого статического сайта-донора (с откатом на встроенный при ошибке)
sudo ./scripts/fake-site.sh --domain ru.example.com --clone-url https://example.org
```

### Диагностика и бэкапы

```bash
# Полный аудит сервисов, TLS/HTTP2, UDS, sniffing, тегов маршрутизации, логов, UFW и BBR
sudo ./scripts/doctor.sh

# Архивный бэкап и восстановление
sudo ./scripts/backup.sh backup
sudo ./scripts/backup.sh list
sudo ./scripts/backup.sh restore /root/cascade-backups/<архив>.tar.gz
```

---

## Вкладка «Белые списки» (опционально)

Установщик и все режимы (`standalone`, `exit`, `entry`, `patch`) работают с официальной `3x-ui` и не требуют никаких изменений. По желанию поверх уже установленной панели можно поставить сборку с **редактируемой вкладкой «Белые списки»**:

- **Публичный репозиторий панели с вкладкой (форк upstream):** <https://github.com/Yar1klamer/3x-ui> (исходники, патч `patches/wl-tab.patch`, `WL-TAB.md`, `BUILD.md`, скриншоты, сборка).
- **Публичный WL-чекер:** <https://github.com/Yar1klamer/wl-checker> — формирует JSON-статусы (`wl_status.json`, `wl_remote_status.json`, `wl_freshness.json`) и читает `checker_config.json`, который пишет панель.
- Подробности и ручные шаги: [`WL-TAB.md`](WL-TAB.md).

Вкладка показывает серверы от внешних чекеров и позволяет из панели менять источники-чекеры, настройки `wl-checker`, свои подписки `extra_sources`, пресеты ping/страна/скорость, WL-тумблер для каждого пользователя и смотреть статистику запросов подписки. WL-ссылки добавляются в `/sub/<subId>` (base64/loon) при включённом WL.

Быстрая установка из готового бинарника (бэкап, проверка SHA-256/ELF, healthcheck и автооткат):

```bash
# Локальный бинарник, собранный из публичного репозитория панели
sudo ./scripts/install-wl-tab.sh --binary /path/to/x-ui-wl

# Или по HTTPS-ссылке с проверкой SHA-256
sudo ./scripts/install-wl-tab.sh --url https://example.com/x-ui-wl --sha256 <hex>

# Откат
sudo ./scripts/install-wl-tab.sh --rollback /root/cascade-backups/wl-tab-<UTC>
```

Каталог состояния по умолчанию — `/var/lib/wl-sub`, переопределяется через `XUI_WL_STATUS_DIR` в systemd drop-in (`systemctl edit x-ui`). Вкладка доступна по адресу `/<webBasePath>/panel/wl`; API: `GET /<webBasePath>/panel/api/wl/servers` и `POST /<webBasePath>/panel/api/wl/settings` (без входа `401`, после входа — `200`). Процессу `x-ui` нужны чтение статусов и запись `panel-settings.json`, `checker_config.json`, `wl-usage.json`; чекеру — чтение `checker_config.json` и запись статусов.

> **Важно:** `x-ui update` перезаписывает кастомный бинарник официальным — после обновления панели WL-сборку нужно установить заново. Вкладка не заменяет штатные механизмы `3x-ui`, не меняет БД панели/конфиг Xray и не запускает чекеры; она пишет только JSON-настройки/статистику в каталог состояния.

---

## Параметры `install.sh`

| Флаг | По умолчанию | Назначение |
| :--- | :--- | :--- |
| `--mode` | интерактивно | `standalone` \| `exit` \| `entry` \| `patch` |
| `--domain` | обязательно | Домен текущего сервера (A-запись должна смотреть на его IPv4) |
| `--email` | обязательно | Почта для сертификата Let's Encrypt |
| `--panel-access` | `path` | Доступ к панели по HTTPS: `path` (секретный путь) \| `ip` (фильтр по `--admin-ip`) \| `localhost` |
| `--admin-ip` | — | IPv4 администратора при `--panel-access ip` |
| `--fp` | `firefox` | TLS uTLS fingerprint в подписках и мосте |
| `--site-theme` | `it-services` | Тема сайта-заглушки: `it-services` \| `cloud-saas` \| `blog` |
| `--site-lang` | `ru`/`en` | Язык сайта (`ru` для `entry`/`patch`, `en` для `standalone`/`exit`) |
| `--clone-url` | — | URL лёгкого сайта для зеркалирования в `/var/www/html` |
| `--refresh-site` | `false` | Принудительно перезаписать существующий сайт в режиме `patch` |
| `--skip-certbot` | `false` | Использовать уже выпущенные сертификаты в `/etc/letsencrypt/live/<domain>` |

---

## Лицензия

[MIT](LICENSE)
