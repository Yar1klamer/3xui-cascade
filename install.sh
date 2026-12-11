#!/usr/bin/env bash
# 3xui-cascade — Automated setup for Standalone or Two-Hop (RU Entry -> Foreign Exit)
# stealth Xray VLESS + XHTTP + TLS (clean nginx :443 HTTP/2 -> UDS -> 3x-ui v3.x).

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=lib/system.sh
source "${SCRIPT_DIR}/lib/system.sh"
# shellcheck source=lib/nginx.sh
source "${SCRIPT_DIR}/lib/nginx.sh"

MODE=""
DOMAIN=""
EMAIL=""
XHTTP_PATH=""
PANEL_PORT=""
PANEL_PATH=""
SUB_PORT=""
SUB_PATH=""
FP="$DEFAULT_FP"
EXIT_DOMAIN=""
EXIT_PATH=""
EXIT_UUID=""
PANEL_ACCESS="path"
ALLOW_IP=""
SITE_THEME="it-services"
SITE_LANG=""
CLONE_URL=""
REFRESH_SITE="false"
SKIP_CERTBOT="false"
CLIENT_UUID=""

usage() {
  cat <<'EOF'
3xui-cascade — Stealth VLESS+XHTTP+TLS setup for 3x-ui v3.x

Usage:
  sudo ./install.sh [options]    (run without --mode on TTY for interactive wizard)

Required flags (for non-interactive mode):
  --mode <standalone|exit|entry|patch>
      standalone : Single foreign/direct VPS (no cascade bridge)
      exit       : Foreign exit VPS for cascade
      entry      : Russian entry VPS (RU direct rules + cascade balancer to exit)
      patch      : Non-destructive fix on existing 3x-ui (sniffing, tags, UDS, clean nginx)
  --domain <fqdn>             Primary domain pointing to this server's IPv4
  --email <email>             Email for Let's Encrypt ACME certificate

Required for --mode entry:
  --exit-domain <fqdn>        Domain of foreign exit server
  --exit-path </path>         Secret XHTTP path configured on exit server
  --exit-uuid <uuid>          Bridge client UUID created on exit server

Optional flags:
  --xhttp-path </path>        Secret XHTTP path (default: random)
  --panel-port <port>         Local 3x-ui panel port (default: 38107 / 40831)
  --panel-path </path/>       Secret URL base path for panel (default: random)
  --panel-access <mode>       path | ip | localhost (default: path)
  --admin-ip <ipv4>           Allowed client IPv4 when --panel-access ip
  --sub-port <port>           Local subscription port (default: 45220)
  --sub-path </path/>         Subscription URL base path (default: random)
  --fp <fingerprint>          TLS uTLS fingerprint (default: firefox)
  --site-theme <theme>        Cover site theme: it-services | cloud-saas | blog (default: it-services)
  --site-lang <ru|en>         Cover site language (default: ru for entry/patch, en for standalone/exit)
  --clone-url <https://...>   Mirror a lightweight static site as cover page (fallback: built-in)
  --refresh-site              Overwrite existing cover site during --mode patch
  --client-uuid <uuid>        Custom UUID for starter client
  --skip-certbot              Reuse existing Let's Encrypt certs in /etc/letsencrypt/live/<domain>
  -h, --help                  Show this help
EOF
  exit 1
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --mode) MODE="${2:-}"; shift 2 ;;
      --domain) DOMAIN="${2:-}"; shift 2 ;;
      --email) EMAIL="${2:-}"; shift 2 ;;
      --xhttp-path) XHTTP_PATH="${2:-}"; shift 2 ;;
      --panel-port) PANEL_PORT="${2:-}"; shift 2 ;;
      --panel-path) PANEL_PATH="${2:-}"; shift 2 ;;
      --panel-access) PANEL_ACCESS="${2:-}"; shift 2 ;;
      --admin-ip) ALLOW_IP="${2:-}"; shift 2 ;;
      --sub-port) SUB_PORT="${2:-}"; shift 2 ;;
      --sub-path) SUB_PATH="${2:-}"; shift 2 ;;
      --fp) FP="${2:-}"; shift 2 ;;
      --exit-domain) EXIT_DOMAIN="${2:-}"; shift 2 ;;
      --exit-path) EXIT_PATH="${2:-}"; shift 2 ;;
      --exit-uuid) EXIT_UUID="${2:-}"; shift 2 ;;
      --site-theme) SITE_THEME="${2:-}"; shift 2 ;;
      --site-lang) SITE_LANG="${2:-}"; shift 2 ;;
      --clone-url) CLONE_URL="${2:-}"; shift 2 ;;
      --refresh-site) REFRESH_SITE="true"; shift ;;
      --client-uuid) CLIENT_UUID="${2:-}"; shift 2 ;;
      --skip-certbot) SKIP_CERTBOT="true"; shift ;;
      -h|--help) usage ;;
      *) die "Unknown argument: $1" ;;
    esac
  done
}

interactive_wizard() {
  echo -e "${C_BOLD}${C_CYAN}=== 3xui-cascade Setup Wizard v${CASCADE_VERSION} ===${C_RESET}"
  echo "1) standalone — Single VPS (no cascade)"
  echo "2) exit       — Foreign exit VPS for cascade"
  echo "3) entry      — Russian entry VPS (RU direct + cascade balancer -> exit)"
  echo "4) patch      — Fix existing 3x-ui (sniffing, routing tags, UDS, clean nginx)"
  local choice=""
  read -rp "Select mode [1-4]: " choice
  case "$choice" in
    1) MODE="standalone" ;;
    2) MODE="exit" ;;
    3) MODE="entry" ;;
    4) MODE="patch" ;;
    *) die "Invalid selection." ;;
  esac

  read -rp "Server domain (e.g. app.example.com): " DOMAIN
  read -rp "Email for Let's Encrypt (e.g. admin@example.com): " EMAIL

  if [[ "$MODE" == "entry" ]]; then
    read -rp "Foreign exit domain: " EXIT_DOMAIN
    read -rp "Foreign exit XHTTP path (e.g. /Abc123xyz): " EXIT_PATH
    read -rp "Foreign exit bridge UUID: " EXIT_UUID
  fi

  echo "Panel public HTTPS access:"
  echo "  1) path      — Secret URL path (works from any IP)"
  echo "  2) ip        — Allowed only for your IPv4 (others get 404)"
  echo "  3) localhost — Hidden from internet (only local 127.0.0.1)"
  read -rp "Panel access [1-3, default 1]: " choice
  case "${choice:-1}" in
    1) PANEL_ACCESS="path" ;;
    2)
      PANEL_ACCESS="ip"
      read -rp "Your admin IPv4 address: " ALLOW_IP
      ;;
    3) PANEL_ACCESS="localhost" ;;
    *) PANEL_ACCESS="path" ;;
  esac

  read -rp "Clone static cover site URL (leave empty for built-in multi-page site): " CLONE_URL
}

preserve_existing_panel_paths_if_patch() {
  [[ "$MODE" == "patch" && -f "$XUIDB" ]] || return 0
  local db_vals
  db_vals=$(python3 - "$XUIDB" <<'PY' 2>/dev/null || true
import sqlite3, sys
conn = sqlite3.connect(sys.argv[1])
s = dict(conn.execute("SELECT key, value FROM settings").fetchall())
print(s.get("webPort", ""))
print(s.get("webBasePath", ""))
print(s.get("subPort", ""))
print(s.get("subPath", ""))
PY
)
  local p_port p_path s_port s_path
  p_port=$(echo "$db_vals" | sed -n '1p')
  p_path=$(echo "$db_vals" | sed -n '2p')
  s_port=$(echo "$db_vals" | sed -n '3p')
  s_path=$(echo "$db_vals" | sed -n '4p')
  [[ -z "$PANEL_PORT" && -n "$p_port" ]] && PANEL_PORT="$p_port"
  [[ -z "$PANEL_PATH" && -n "$p_path" && "$p_path" != "/" ]] && PANEL_PATH="$p_path"
  [[ -z "$SUB_PORT" && -n "$s_port" ]] && SUB_PORT="$s_port"
  [[ -z "$SUB_PATH" && -n "$s_path" && "$s_path" != "/" ]] && SUB_PATH="$s_path"
}

should_generate_cover_site() {
  if [[ "$MODE" != "patch" || "$REFRESH_SITE" == "true" || -n "$CLONE_URL" ]]; then
    return 0
  fi
  if [[ ! -f /var/www/html/index.html ]]; then
    return 0
  fi
  if grep -qiE "Under Maintenance|Welcome to nginx|TechFix Support" /var/www/html/index.html 2>/dev/null; then
    return 0
  fi
  return 1
}

main() {
  parse_args "$@"
  require_root
  require_ubuntu_debian

  if [[ -z "$MODE" ]]; then
    if [[ -t 0 ]]; then
      interactive_wizard
    else
      usage
    fi
  fi

  case "$MODE" in
    standalone|exit|entry|patch) ;;
    *) die "Unsupported --mode '${MODE}'. Must be standalone, exit, entry, or patch." ;;
  esac

  validate_domain "$DOMAIN" || die "Valid --domain is required (got '${DOMAIN}')."
  [[ -n "$EMAIL" ]] || die "--email is required."

  if [[ "$MODE" == "entry" ]]; then
    validate_domain "$EXIT_DOMAIN" || die "Valid --exit-domain is required for entry mode."
    [[ -n "$EXIT_PATH" ]] || die "--exit-path is required for entry mode."
    EXIT_PATH=$(normalize_path_slash "$EXIT_PATH")
    validate_uuid "$EXIT_UUID" || die "Valid --exit-uuid is required for entry mode."
  fi

  case "$PANEL_ACCESS" in
    path|secret-path|localhost) ;;
    ip|ip-allow)
      validate_ipv4 "$ALLOW_IP" || die "--panel-access ${PANEL_ACCESS} requires valid --admin-ip IPv4."
      ;;
    *) die "Unsupported --panel-access '${PANEL_ACCESS}'. Use path, ip, or localhost." ;;
  esac

  preserve_existing_panel_paths_if_patch

  [[ -n "$XHTTP_PATH" ]] && XHTTP_PATH=$(normalize_path_slash "$XHTTP_PATH") || XHTTP_PATH="/$(rand_alnum 12)"
  [[ -n "$PANEL_PORT" ]] || { [[ "$MODE" == "exit" ]] && PANEL_PORT="40831" || PANEL_PORT="38107"; }
  validate_port "$PANEL_PORT" || die "Invalid --panel-port '${PANEL_PORT}'."
  [[ -n "$PANEL_PATH" ]] && PANEL_PATH=$(normalize_path_dir "$PANEL_PATH") || PANEL_PATH="/$(rand_alnum 10)/"
  [[ -n "$SUB_PORT" ]] || SUB_PORT="45220"
  validate_port "$SUB_PORT" || die "Invalid --sub-port '${SUB_PORT}'."
  [[ -n "$SUB_PATH" ]] && SUB_PATH=$(normalize_path_dir "$SUB_PATH") || SUB_PATH="/$(rand_alnum 10)/"

  if [[ -z "$SITE_LANG" ]]; then
    if [[ "$MODE" == "entry" || "$MODE" == "patch" ]]; then
      SITE_LANG="ru"
    else
      SITE_LANG="en"
    fi
  fi

  local fresh_install="false"
  [[ ! -x "$XUI_BIN" ]] && fresh_install="true"

  backup_state "pre_${MODE}"

  local pub_ip="" ssh_port=""
  pub_ip=$(get_public_ipv4 || true)
  ssh_port=$(detect_ssh_port)
  if [[ -n "$pub_ip" ]]; then
    log_info "Detected server public IPv4: ${pub_ip} (SSH port: ${ssh_port})"
    check_dns_matches_server "$DOMAIN" "$pub_ip" || log_warn "Continuing despite DNS warning..."
  fi

  install_base_packages
  configure_sysctl_bbr
  configure_firewall "$ssh_port" "$SUB_PORT" "$PANEL_PORT"
  install_or_verify_3xui "$PANEL_PORT" "$PANEL_PATH"
  if [[ "$MODE" == "entry" || "$MODE" == "patch" ]]; then
    ensure_geodata
  fi
  issue_tls_certificate "$DOMAIN" "$EMAIL" "$SKIP_CERTBOT"

  if should_generate_cover_site; then
    local site_args=(--domain "$DOMAIN" --theme "$SITE_THEME" --lang "$SITE_LANG")
    [[ -n "$CLONE_URL" ]] && site_args+=(--clone-url "$CLONE_URL")
    bash "${SCRIPT_DIR}/scripts/fake-site.sh" "${site_args[@]}"
  else
    log_info "Preserving existing cover site in /var/www/html (use --refresh-site to overwrite)."
  fi

  local prov_args=(
    --mode "$MODE"
    --domain "$DOMAIN"
    --xhttp-path "$XHTTP_PATH"
    --panel-port "$PANEL_PORT"
    --panel-path "$PANEL_PATH"
    --sub-port "$SUB_PORT"
    --sub-path "$SUB_PATH"
    --fp "$FP"
    --uds-path "$UDS_PATH"
  )
  [[ -n "$CLIENT_UUID" ]] && prov_args+=(--client-uuid "$CLIENT_UUID")
  if [[ "$MODE" == "entry" ]]; then
    prov_args+=(--exit-domain "$EXIT_DOMAIN" --exit-path "$EXIT_PATH" --exit-uuid "$EXIT_UUID")
  fi

  log_info "Provisioning 3x-ui v3.x via official API..."
  local prov_out summary_json
  prov_out=$(python3 "${SCRIPT_DIR}/lib/xui_provision.py" "${prov_args[@]}")
  summary_json=$(echo "$prov_out" | awk -F'CASCADE_SUMMARY_JSON=' '/CASCADE_SUMMARY_JSON=/{print $2; exit}')
  [[ -n "$summary_json" ]] || die "Provisioner failed to return summary JSON."

  local effective_xhttp legacy_json
  effective_xhttp=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("xhttp_path",""))' "$summary_json")
  legacy_json=$(python3 -c 'import json,sys; print(json.dumps(json.loads(sys.argv[1]).get("legacy_proxies",[])))' "$summary_json")
  [[ -n "$effective_xhttp" ]] && XHTTP_PATH="$effective_xhttp"

  write_clean_nginx_main_conf
  write_nginx_site_vhost \
    "$DOMAIN" \
    "$XHTTP_PATH" \
    "$PANEL_PORT" \
    "$PANEL_PATH" \
    "$SUB_PORT" \
    "$SUB_PATH" \
    "$PANEL_ACCESS" \
    "$ALLOW_IP" \
    "$UDS_PATH" \
    "/var/www/html" \
    "$legacy_json"

  echo ""
  echo -e "${C_BOLD}${C_GREEN}=== 3xui-cascade Setup Complete (${MODE}) ===${C_RESET}"
  python3 - "$summary_json" "$PANEL_ACCESS" <<'PY'
import json, sys
s = json.loads(sys.argv[1])
access = sys.argv[2]
print(f"Domain      : {s['domain']}")
print(f"Panel URL   : {s['panel_url']} (access={access})")
print(f"Sub URL     : {s['sub_url']}")
print(f"XHTTP Path  : {s['xhttp_path']}")
print(f"Client UUID : {s['client_uuid']}")
print(f"Active Tags : {', '.join(s.get('active_tags') or [])}")
PY

  if [[ "$fresh_install" == "true" && -r /etc/x-ui/install-result.env ]]; then
    local x_user x_pass
    x_user=$(awk -F= '/^XUI_USERNAME=/{print $2}' /etc/x-ui/install-result.env | tr -d "'\"")
    x_pass=$(awk -F= '/^XUI_PASSWORD=/{print $2}' /etc/x-ui/install-result.env | tr -d "'\"")
    [[ -n "$x_user" ]] && log_info "Initial 3x-ui username: ${x_user}"
    [[ -n "$x_pass" ]] && log_warn "Initial 3x-ui password: ${x_pass} (change immediately after login!)"
  fi

  if [[ "$MODE" == "exit" ]]; then
    echo ""
    log_info "Next step on your RU entry server:"
    echo "  sudo ./install.sh --mode entry --domain <RU_DOMAIN> --email ${EMAIL} \\"
    echo "    --exit-domain ${DOMAIN} --exit-path ${XHTTP_PATH} \\"
    echo "    --exit-uuid $(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["client_uuid"])' "$summary_json")"
  fi
  log_info "Run 'sudo ./scripts/doctor.sh' to verify routing, sniffing, UDS, and TLS."
}

main "$@"
