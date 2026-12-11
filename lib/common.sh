#!/usr/bin/env bash
# Common helpers, logging, preflight checks, and safe configuration helpers for 3xui-cascade.

set -Eeuo pipefail

CASCADE_VERSION="1.0.0"
XUIDB="/etc/x-ui/x-ui.db"
XUI_BIN="/usr/local/x-ui/x-ui"
UDS_PATH="/dev/shm/uds2023.sock"
DEFAULT_FP="firefox"

if [[ -t 1 ]]; then
  C_RED='\033[0;31m'
  C_GREEN='\033[0;32m'
  C_YELLOW='\033[0;33m'
  C_BLUE='\033[0;34m'
  C_CYAN='\033[0;36m'
  C_BOLD='\033[1m'
  C_RESET='\033[0m'
else
  C_RED='' C_GREEN='' C_YELLOW='' C_BLUE='' C_CYAN='' C_BOLD='' C_RESET=''
fi

log_info()  { printf '%b[INFO]%b %s\n'  "$C_BLUE"   "$C_RESET" "$*"; }
log_ok()    { printf '%b[OK]%b %s\n'    "$C_GREEN"  "$C_RESET" "$*"; }
log_warn()  { printf '%b[WARN]%b %s\n'  "$C_YELLOW" "$C_RESET" "$*"; }
log_err()   { printf '%b[ERR]%b %s\n'   "$C_RED"    "$C_RESET" "$*" >&2; }
die()       { log_err "$*"; exit 1; }

require_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die "Run this script as root (sudo)."
}

require_ubuntu_debian() {
  [[ -r /etc/os-release ]] || die "/etc/os-release not found."
  # shellcheck disable=SC1091
  source /etc/os-release
  case "${ID:-}" in
    ubuntu|debian) ;;
    *) log_warn "Detected ${PRETTY_NAME:-unknown}. Tested primarily on Ubuntu 22.04/24.04/26.04 and Debian 12+." ;;
  esac
}

rand_alnum() {
  local len="${1:-12}"
  tr -dc 'A-Za-z0-9' </dev/urandom | head -c "$len"
}

rand_lower() {
  local len="${1:-16}"
  tr -dc 'a-z0-9' </dev/urandom | head -c "$len"
}

gen_uuid() {
  if command -v uuidgen >/dev/null 2>&1; then
    uuidgen | tr '[:upper:]' '[:lower:]'
  else
    python3 -c 'import uuid; print(uuid.uuid4())'
  fi
}

normalize_path_slash() {
  # Returns /segment (leading slash, no trailing slash)
  local p="${1:-}"
  p="${p#/}"
  p="${p%/}"
  printf '/%s' "$p"
}

normalize_path_dir() {
  # Returns /segment/ (leading and trailing slash, required by 3x-ui webBasePath & subPath)
  local p="${1:-}"
  p="${p#/}"
  p="${p%/}"
  printf '/%s/' "$p"
}

validate_domain() {
  local d="${1:-}"
  [[ "$d" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$ ]]
}

validate_port() {
  local p="${1:-}"
  [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 ))
}

validate_ipv4() {
  local ip="${1:-}"
  python3 - "$ip" <<'PY' 2>/dev/null
import ipaddress, sys
ip = ipaddress.ip_address(sys.argv[1])
sys.exit(0 if ip.version == 4 else 1)
PY
}

validate_uuid() {
  local u="${1:-}"
  [[ "$u" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]
}

detect_ssh_port() {
  local p=""
  if command -v ss >/dev/null 2>&1; then
    p=$(ss -tlnp 2>/dev/null | awk '/sshd|ssh\.socket/ {print $4}' | sed -n 's/.*:\([0-9]\+\)$/\1/p' | head -n1 || true)
  fi
  if [[ -z "$p" && -r /etc/ssh/sshd_config ]]; then
    p=$(awk '/^[[:space:]]*Port[[:space:]]+[0-9]+/{print $2; exit}' /etc/ssh/sshd_config || true)
  fi
  echo "${p:-22}"
}

get_public_ipv4() {
  local ip=""
  for url in "https://api.ipify.org" "https://ifconfig.me/ip" "https://icanhazip.com"; do
    ip=$(curl -4 -fsS --max-time 6 "$url" 2>/dev/null | tr -d '[:space:]' || true)
    if validate_ipv4 "$ip"; then
      printf '%s' "$ip"
      return 0
    fi
  done
  return 1
}

check_dns_matches_server() {
  local domain="$1"
  local server_ip="${2:-}"
  local resolved=""
  resolved=$(getent ahostsv4 "$domain" 2>/dev/null | awk 'NR==1{print $1}' || true)
  if [[ -z "$resolved" ]]; then
    resolved=$(python3 - "$domain" <<'PY' 2>/dev/null || true
import socket, sys
try:
    print(socket.gethostbyname(sys.argv[1]))
except Exception:
    pass
PY
)
  fi
  if [[ -z "$resolved" ]]; then
    log_warn "Domain ${domain} does not resolve to an IPv4 address yet."
    return 1
  fi
  if [[ -n "$server_ip" && "$resolved" != "$server_ip" ]]; then
    log_warn "Domain ${domain} resolves to ${resolved}, while server public IPv4 appears to be ${server_ip}."
    return 1
  fi
  log_ok "DNS OK: ${domain} -> ${resolved}"
  return 0
}

backup_state() {
  local tag="${1:-cascade}"
  local bdir="/root/backup_${tag}_$(date +%Y%m%d_%H%M%S)"
  mkdir -p "$bdir"
  [[ -f "$XUIDB" ]] && cp -a "$XUIDB" "$bdir/x-ui.db"
  [[ -d /etc/nginx ]] && cp -a /etc/nginx "$bdir/nginx"
  [[ -d /var/www/html ]] && cp -a /var/www/html "$bdir/html"
  [[ -f /etc/sysctl.d/99-cascade.conf ]] && cp -a /etc/sysctl.d/99-cascade.conf "$bdir/"
  log_ok "Backup saved to ${bdir}"
}

detect_nginx_http2_mode() {
  local ver=""
  ver=$(nginx -v 2>&1 | sed -n 's/.*nginx\/\([0-9.]*\).*/\1/p' || true)
  if [[ -z "$ver" ]]; then
    echo "new"
    return
  fi
  python3 - "$ver" <<'PY'
import sys
parts = [int(x) for x in sys.argv[1].split(".")[:3]]
while len(parts) < 3:
    parts.append(0)
print("new" if tuple(parts) >= (1, 25, 1) else "legacy")
PY
}

wait_for_port() {
  local host="$1" port="$2" tries="${3:-30}"
  local i=0
  while (( i < tries )); do
    if python3 - "$host" "$port" <<'PY' 2>/dev/null
import socket, sys
with socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=1):
    pass
PY
    then
      return 0
    fi
    sleep 1
    ((i+=1))
  done
  return 1
}
