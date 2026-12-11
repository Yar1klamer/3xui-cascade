#!/usr/bin/env bash
# Multi-page disguise website generator (or static mirror via --clone-url) for 3xui-cascade.

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
source "${SCRIPT_DIR}/../lib/common.sh"

THEME="it-services"
LANG_CODE="ru"
DOMAIN="example.com"
WEB_ROOT="/var/www/html"
CLONE_URL=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --domain)    DOMAIN="${2:-}"; shift 2 ;;
    --theme)     THEME="${2:-}"; shift 2 ;;
    --lang)      LANG_CODE="${2:-}"; shift 2 ;;
    --web-root)  WEB_ROOT="${2:-}"; shift 2 ;;
    --clone-url) CLONE_URL="${2:-}"; shift 2 ;;
    -h|--help)
      echo "Usage: sudo $0 --domain app.example.com [--theme it-services|cloud-saas|blog] [--lang ru|en] [--clone-url https://...]"
      exit 0
      ;;
    *) die "Unknown argument: $1" ;;
  esac
done

require_root
mkdir -p "$WEB_ROOT"

if [[ -n "$CLONE_URL" ]]; then
  log_info "Cloning static cover site from ${CLONE_URL}..."
  tmp_dir=$(mktemp -d /tmp/cascade-clone.XXXXXX)
  if wget --mirror --convert-links --adjust-extension --page-requisites --no-parent \
      --no-host-directories --timeout=15 --tries=2 -e robots=off \
      --user-agent="Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:138.0) Gecko/20100101 Firefox/138.0" \
      -P "$tmp_dir" "$CLONE_URL" >/dev/null 2>&1 \
      && [[ -s "${tmp_dir}/index.html" ]]; then
    find "$WEB_ROOT" -mindepth 1 -maxdepth 1 ! -name ".well-known" -exec rm -rf {} +
    cp -a "${tmp_dir}/." "$WEB_ROOT/"
    id -u www-data >/dev/null 2>&1 && chown -R www-data:www-data "$WEB_ROOT"
    rm -rf "$tmp_dir"
    log_ok "Static cover site mirrored into ${WEB_ROOT}."
    exit 0
  fi
  rm -rf "$tmp_dir"
  log_warn "Clone from ${CLONE_URL} failed; falling back to built-in multi-page template."
fi

log_info "Generating multi-page cover site (theme=${THEME}, lang=${LANG_CODE}, domain=${DOMAIN})..."
find "$WEB_ROOT" -mindepth 1 -maxdepth 1 ! -name ".well-known" -exec rm -rf {} +
mkdir -p "${WEB_ROOT}/assets"

python3 - "$WEB_ROOT" "$DOMAIN" "$THEME" "$LANG_CODE" <<'PY'
import html, os, sys

root, domain, theme, lang = sys.argv[1:5]
dom_esc = html.escape(domain)
brand = dom_esc.split(".")[0].capitalize() + (" Системы" if lang == "ru" else " Systems")

THEMES = {
    ("it-services", "ru"): {
        "brand": f"{brand}",
        "accent": "#2563eb",
        "nav": [("index.html", "Главная"), ("services.html", "Услуги"), ("about.html", "О компании"), ("contacts.html", "Контакты")],
        "hero_h": "Надёжная ИТ-инфраструктура для рабочих задач",
        "hero_p": "Проектируем отказоустойчивые серверные кластеры, настраиваем балансировку трафика, мониторинг и резервное копирование.",
        "cards": [
            ("Аудит и сети", "Диагностика маршрутизации, настройка TLS и оптимизация задержек между площадками."),
            ("DevOps-сопровождение", "Автоматизация деплоя на Ubuntu/Debian, systemd-юниты, бэкапы и алертинг."),
            ("Веб-платформы", "Настройка обратных прокси на nginx с HTTP/2, кэшированием и защитой конфигурации."),
        ],
        "services_body": "Выполняем плановую миграцию сервисов без простоя, настройку файрволов UFW/nftables, автоматический выпуск сертификатов Let's Encrypt и регулярный аудит логов.",
        "about_body": "Команда инженеров с опытом эксплуатации распределённых систем в России и Европе. Работаем по фиксированным SLA и прозрачным техническим регламентам.",
        "contacts_body": f"Технические обращения и заявки на аудит принимаются по адресу support@{dom_esc}.",
        "not_found": "Страница не найдена",
        "back": "Вернуться на главную",
    },
    ("cloud-saas", "ru"): {
        "brand": f"{brand} Cloud",
        "accent": "#0f766e",
        "nav": [("index.html", "Обзор"), ("services.html", "Модули"), ("about.html", "Архитектура"), ("contacts.html", "Поддержка")],
        "hero_h": "Единая телеметрия и контроль доступности сервисов",
        "hero_p": "Лёгкий веб-портал для сбора метрик нагрузки, проверки TLS-сертификатов и уведомлений об инцидентах в реальном времени.",
        "cards": [
            ("TLS и HTTP/2", "Контроль сроков действия сертификатов, проверка цепочек и протоколов шифрования."),
            ("Задержки и RTT", "Непрерывные замеры отклика между узлами и автоматическое переключение маршрутов."),
            ("Журналы событий", "Хранение сводок доступности и экспорт отчётов в Markdown и JSON."),
        ],
        "services_body": "Модули проверки работают с минимальным потреблением памяти и не требуют тяжёлых агентов.",
        "about_body": "Платформа развивается как независимый инструмент наблюдаемости для небольших команд эксплуатации.",
        "contacts_body": f"По вопросам подключения и тестового доступа пишите на ops@{dom_esc}.",
        "not_found": "Раздел не найден",
        "back": "На главную",
    },
    ("blog", "ru"): {
        "brand": f"{brand} Журнал",
        "accent": "#4f46e5",
        "nav": [("index.html", "Заметки"), ("services.html", "Практики"), ("about.html", "Об авторе"), ("contacts.html", "Обратная связь")],
        "hero_h": "Технические заметки о Linux, сетях и автоматизации",
        "hero_p": "Личный инженерный блог с разборами конфигурации nginx, оптимизации TCP/BBR и сценариев резервного копирования.",
        "cards": [
            ("Тюнинг nginx", "Переход на HTTP/2, настройка keepalive и очистка лишних заголовков."),
            ("Диагностика каналов", "Практические сценарии проверки задержек, MTU и доступности портов."),
            ("Автоматизация", "Идемпотентные bash- и python-скрипты для сопровождения небольших VPS."),
        ],
        "services_body": "Подборка проверенных рецептов: от выпуска сертификатов certbot до настройки локальных сокетов и ротации логов.",
        "about_body": "Независимый технический дневник системного администратора. Все материалы основаны на реальных стендах.",
        "contacts_body": f"По вопросам и замечаниям к статьям: editor@{dom_esc}.",
        "not_found": "Запись не найдена",
        "back": "На главную",
    },
    ("it-services", "en"): {
        "brand": f"{brand}",
        "accent": "#2563eb",
        "nav": [("index.html", "Home"), ("services.html", "Services"), ("about.html", "About"), ("contacts.html", "Contact")],
        "hero_h": "Resilient Linux & Edge Infrastructure",
        "hero_p": "We architect low-latency reverse proxies, TLS 1.3 ingress endpoints, automated backups, and deterministic observability pipelines.",
        "cards": [
            ("Edge Routing", "Clean HTTP/2 termination, automated certificate lifecycles, and zero-downtime reloads."),
            ("System Hardening", "Minimal exposed surface, strict firewalling, and kernel network stack tuning."),
            ("Telemetry", "Continuous latency probing and automated failover across regional providers."),
        ],
        "services_body": "Full-stack Linux administration for Ubuntu LTS clusters, including nginx optimization, BBR tuning, and disaster recovery drills.",
        "about_body": "Independent engineering practice focused on predictable uptime and clean, auditable configurations.",
        "contacts_body": f"Operational inquiries: hello@{dom_esc}.",
        "not_found": "Page Not Found",
        "back": "Back to Home",
    },
    ("cloud-saas", "en"): {
        "brand": f"{brand} Cloud",
        "accent": "#0f766e",
        "nav": [("index.html", "Overview"), ("services.html", "Modules"), ("about.html", "Platform"), ("contacts.html", "Support")],
        "hero_h": "Predictable Latency Monitoring for Distributed Services",
        "hero_p": "Track TLS handshakes, HTTP/2 connection reuse, and regional availability from a minimal static dashboard.",
        "cards": [
            ("TLS Inspection", "Automated expiry alerts and ALPN negotiation verification."),
            ("Active Health", "30-second synthetic probes across primary and backup uplinks."),
            ("Clean Reports", "Exportable diagnostics with zero third-party browser trackers."),
        ],
        "services_body": "Built for low-footprint virtual machines with minimal RAM overhead.",
        "about_body": "Designed by systems engineers for small infrastructure teams.",
        "contacts_body": f"Support channel: status@{dom_esc}.",
        "not_found": "404 — Not Found",
        "back": "Return Home",
    },
    ("blog", "en"): {
        "brand": f"{brand} Notes",
        "accent": "#4f46e5",
        "nav": [("index.html", "Posts"), ("services.html", "Guides"), ("about.html", "About"), ("contacts.html", "Contact")],
        "hero_h": "Field Notes on Linux Networking & Self-Hosting",
        "hero_p": "Engineering write-ups covering reverse proxies, Unix domain sockets, BBR tuning, and zero-downtime maintenance.",
        "cards": [
            ("HTTP/2 & TLS", "Tuning modern cipher suites and eliminating handshake anomalies."),
            ("Socket IPC", "Replacing local loopback hops with permission-scoped Unix sockets."),
            ("Backups", "Reproducible tarball snapshots and automated integrity verification."),
        ],
        "services_body": "Step-by-step checklists for hardening Ubuntu LTS virtual servers.",
        "about_body": "Independent notes maintained by a Linux systems engineer.",
        "contacts_body": f"Feedback: notes@{dom_esc}.",
        "not_found": "Article Not Found",
        "back": "Back Home",
    },
}

cfg = THEMES.get((theme, lang)) or THEMES[("it-services", "ru" if lang == "ru" else "en")]

css = f"""
:root {{
  --bg: #f8fafc;
  --surface: #ffffff;
  --text: #0f172a;
  --muted: #475569;
  --border: #e2e8f0;
  --accent: {cfg["accent"]};
}}
* {{ box-sizing: border-box; margin: 0; padding: 0; }}
body {{
  font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
  background: var(--bg);
  color: var(--text);
  line-height: 1.6;
}}
header {{
  background: var(--surface);
  border-bottom: 1px solid var(--border);
}}
.wrap {{
  max-width: 960px;
  margin: 0 auto;
  padding: 0 20px;
}}
.topbar {{
  display: flex;
  justify-content: space-between;
  align-items: center;
  min-height: 64px;
  gap: 16px;
  flex-wrap: wrap;
}}
.brand {{ font-weight: 700; font-size: 1.05rem; color: var(--text); text-decoration: none; }}
nav {{ display: flex; gap: 20px; flex-wrap: wrap; }}
nav a {{ color: var(--muted); text-decoration: none; font-size: 0.95rem; }}
nav a:hover, nav a.active {{ color: var(--accent); font-weight: 600; }}
main {{ padding: 48px 0; }}
.hero {{
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: 12px;
  padding: 36px;
  margin-bottom: 28px;
}}
.hero h1 {{ font-size: 1.9rem; margin-bottom: 12px; line-height: 1.25; }}
.hero p {{ color: var(--muted); max-width: 68ch; }}
.grid {{
  display: grid;
  grid-template-columns: repeat(auto-fit, minmax(240px, 1fr));
  gap: 18px;
}}
.card {{
  background: var(--surface);
  border: 1px solid var(--border);
  border-radius: 10px;
  padding: 22px;
}}
.card h2 {{ font-size: 1.08rem; margin-bottom: 8px; color: var(--accent); }}
.card p {{ color: var(--muted); font-size: 0.94rem; }}
footer {{
  border-top: 1px solid var(--border);
  padding: 24px 0;
  color: var(--muted);
  font-size: 0.88rem;
}}
"""
with open(os.path.join(root, "assets", "style.css"), "w", encoding="utf-8") as f:
    f.write(css.strip() + "\n")

def render_page(filename, title, body_html):
    nav_links = []
    for href, label in cfg["nav"]:
        active_attr = ' class="active"' if href == filename else ""
        nav_links.append(f'<a href="{href}"{active_attr}>{label}</a>')
    nav_html = "\n".join(nav_links)
    doc = f"""<!DOCTYPE html>
<html lang="{lang}">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>{html.escape(title)} — {cfg["brand"]}</title>
  <link rel="stylesheet" href="/assets/style.css">
</head>
<body>
  <header>
    <div class="wrap topbar">
      <a class="brand" href="/">{cfg["brand"]}</a>
      <nav>{nav_html}</nav>
    </div>
  </header>
  <main class="wrap">
    {body_html}
  </main>
  <footer>
    <div class="wrap">&copy; 2026 {cfg["brand"]} &middot; {dom_esc}</div>
  </footer>
</body>
</html>
"""
    with open(os.path.join(root, filename), "w", encoding="utf-8") as f:
        f.write(doc)

cards_html = "\n".join(
    f'<div class="card"><h2>{c_h}</h2><p>{c_p}</p></div>' for c_h, c_p in cfg["cards"]
)
render_page("index.html", cfg["brand"], f'<section class="hero"><h1>{cfg["hero_h"]}</h1><p>{cfg["hero_p"]}</p></section><section class="grid">{cards_html}</section>')
render_page("services.html", cfg["nav"][1][1], f'<section class="hero"><h1>{cfg["nav"][1][1]}</h1><p>{cfg["services_body"]}</p></section>')
render_page("about.html", cfg["nav"][2][1], f'<section class="hero"><h1>{cfg["nav"][2][1]}</h1><p>{cfg["about_body"]}</p></section>')
render_page("contacts.html", cfg["nav"][3][1], f'<section class="hero"><h1>{cfg["nav"][3][1]}</h1><p>{cfg["contacts_body"]}</p></section>')
render_page("404.html", "404", f'<section class="hero"><h1>404 &mdash; {cfg["not_found"]}</h1><p><a href="/">{cfg["back"]}</a></p></section>')

with open(os.path.join(root, "robots.txt"), "w", encoding="utf-8") as f:
    f.write(f"User-agent: *\nAllow: /\nSitemap: https://{domain}/sitemap.xml\n")

urls = "\n".join(f"  <url><loc>https://{domain}/{h}</loc></url>" for h, _ in cfg["nav"])
with open(os.path.join(root, "sitemap.xml"), "w", encoding="utf-8") as f:
    f.write(f'<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n{urls}\n</urlset>\n')
PY

id -u www-data >/dev/null 2>&1 && chown -R www-data:www-data "$WEB_ROOT"
log_ok "Multi-page cover site generated in ${WEB_ROOT}."
