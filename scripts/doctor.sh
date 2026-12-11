#!/usr/bin/env bash
# Health, stealth & consistency audit script for 3xui-cascade.

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
source "${SCRIPT_DIR}/../lib/common.sh"

require_root

PASS=0
WARN=0
FAIL=0

ok()   { ((PASS+=1)); log_ok "$*"; }
warn() { ((WARN+=1)); log_warn "$*"; }
fail() { ((FAIL+=1)); log_err "$*"; }

echo -e "${C_BOLD}=== 3xui-cascade Doctor ===${C_RESET}"

# 1. Services
for svc in nginx x-ui; do
  if systemctl is-active --quiet "$svc"; then
    ok "Service ${svc} is active"
  else
    fail "Service ${svc} is NOT active"
  fi
done

# 2. nginx syntax & absence of stream/proxy_protocol conflicts
if nginx -t >/dev/null 2>&1; then
  ok "nginx -t passed"
else
  fail "nginx -t failed"
fi

if grep -qE '^\s*stream\s*\{' /etc/nginx/nginx.conf 2>/dev/null; then
  warn "nginx stream {} block still present in /etc/nginx/nginx.conf"
else
  ok "No nginx stream/ssl_preread layer on :443"
fi

# 3. Local TLS 1.3 + HTTP/2 handshake check against active vhosts
if command -v openssl >/dev/null 2>&1; then
  domain_checked=""
  for vhost in /etc/nginx/sites-enabled/*.conf; do
    [[ -r "$vhost" ]] || continue
    dom=$(awk '/server_name[[:space:]]+/{gsub(/;/,"",$2); if($2 != "_") {print $2; exit}}' "$vhost")
    [[ -n "$dom" ]] || continue
    domain_checked="$dom"
    tls_out=$(openssl s_client -connect 127.0.0.1:443 -servername "$dom" -alpn h2 </dev/null 2>/dev/null || true)
    if echo "$tls_out" | grep -q "ALPN protocol: h2"; then
      ok "Local HTTPS (${dom}): TLS + HTTP/2 (h2) handshake OK"
    else
      warn "Local HTTPS (${dom}): ALPN h2 not negotiated in s_client test"
    fi
    break
  done
  [[ -n "$domain_checked" ]] || warn "No enabled nginx vhosts found under /etc/nginx/sites-enabled"
fi

# 4. UDS socket permissions
if [[ -S "$UDS_PATH" ]]; then
  ok "UDS socket exists: $(stat -c '%a %U:%G %n' "$UDS_PATH")"
else
  fail "UDS socket missing: ${UDS_PATH}"
fi

# 5. SQLite + Xray config consistency
if [[ -f "$XUIDB" ]]; then
  py_report=$(python3 - "$XUIDB" <<'PY'
import json, os, sqlite3, sys

db_path = sys.argv[1]
conn = sqlite3.connect(db_path)
settings = dict(conn.execute("SELECT key, value FROM settings").fetchall())
inbounds = conn.execute("SELECT id, remark, listen, port, protocol, tag, stream_settings, sniffing, enable FROM inbounds").fetchall()
hosts_tbl = conn.execute("SELECT name FROM sqlite_master WHERE type='table' AND name='hosts'").fetchone()
hosts = conn.execute("SELECT address, port, security, fingerprint, alpn FROM hosts WHERE is_disabled=0").fetchall() if hosts_tbl else []
conn.close()

def emit(level, msg):
    print(f"{level}|{msg}")

web_listen = settings.get("webListen", "")
sub_listen = settings.get("subListen", "")
if web_listen == "127.0.0.1":
    emit("OK", f"Panel webListen bound to localhost ({web_listen}:{settings.get('webPort')})")
else:
    emit("WARN", f"Panel webListen is '{web_listen or '0.0.0.0'}' (expected 127.0.0.1)")

if sub_listen == "127.0.0.1":
    emit("OK", f"Sub subListen bound to localhost ({sub_listen}:{settings.get('subPort')})")
else:
    emit("WARN", f"Sub subListen is '{sub_listen or '0.0.0.0'}' (expected 127.0.0.1)")

if (settings.get("subCertFile") or "").strip():
    emit("WARN", "subCertFile is non-empty (nginx proxy_pass http:// prefers plain HTTP upstream)")

active_tags = []
for ib_id, remark, listen, port, proto, tag, st_s, sn_s, en in inbounds:
    if not en:
        continue
    active_tags.append(tag)
    sn = json.loads(sn_s or "{}")
    st = json.loads(st_s or "{}")
    if sn.get("enabled"):
        emit("OK", f"Inbound #{ib_id} ({tag}) sniffing=true")
    else:
        emit("FAIL", f"Inbound #{ib_id} ({tag}) sniffing=false")
    if st.get("security") == "reality":
        emit("WARN", f"Inbound #{ib_id} ({tag}) uses REALITY")
    if (listen or "") in ("", "0.0.0.0", "::"):
        emit("WARN", f"Inbound #{ib_id} ({tag}) listens on {listen or '0.0.0.0'} instead of 127.0.0.1/UDS")

for addr, hport, sec, fp, alpn in hosts:
    if fp == "chrome":
        emit("WARN", f"Host {addr}:{hport} uses fp=chrome (consider fp=firefox for RU DPI resilience)")
    else:
        emit("OK", f"Host {addr}:{hport} security={sec} fp={fp} alpn={alpn}")

cfg_path = "/usr/local/x-ui/bin/config.json"
if os.path.exists(cfg_path):
    cfg = json.load(open(cfg_path))
    cfg_tags = {ib.get("tag") for ib in cfg.get("inbounds", []) if ib.get("tag")}
    for rule in cfg.get("routing", {}).get("rules", []):
        for t in rule.get("inboundTag", []):
            if t not in cfg_tags:
                emit("FAIL", f"Dangling routing inboundTag '{t}' missing from config.json inbounds!")
    outs = [o for o in cfg.get("outbounds", []) if o.get("tag") not in ("direct", "blocked", "block", "api")]
    if outs:
        emit("OK", f"Foreign outbounds configured: {[o.get('tag') for o in outs]}")
        for o in outs:
            fp = ((o.get("streamSettings") or {}).get("tlsSettings") or {}).get("fingerprint")
            if fp == "chrome":
                emit("WARN", f"Outbound '{o.get('tag')}' uses fp=chrome (consider fp=firefox)")
    else:
        emit("OK", "Direct exit/standalone mode (no foreign outbounds)")
else:
    emit("WARN", f"Compiled Xray config missing: {cfg_path}")
PY
)
  while IFS='|' read -r lvl msg; do
    [[ -n "$lvl" ]] || continue
    case "$lvl" in
      OK) ok "$msg" ;;
      WARN) warn "$msg" ;;
      FAIL) fail "$msg" ;;
    esac
  done <<< "$py_report"
else
  fail "Database not found: ${XUIDB}"
fi

# 6. Recent Xray deprecation / TLS errors in journald
if command -v journalctl >/dev/null 2>&1; then
  recent_warns=$(journalctl -u x-ui -n 40 --no-pager 2>/dev/null | grep -iE "deprecated|failed to|unexpected ccs" | tail -n 3 || true)
  if [[ -n "$recent_warns" ]]; then
    warn "Recent x-ui/Xray warnings detected in journalctl (check: journalctl -u x-ui -n 50)"
  else
    ok "No recent Xray deprecation/TLS errors in journalctl"
  fi
fi

# 7. UFW & BBR
if ufw status 2>/dev/null | grep -q "Status: active"; then
  ok "UFW active"
else
  warn "UFW is not active"
fi

cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "unknown")
if [[ "$cc" == "bbr" ]]; then
  ok "TCP congestion control: bbr"
else
  warn "TCP congestion control: ${cc} (expected bbr)"
fi

echo -e "${C_BOLD}Summary:${C_RESET} PASS=${PASS} WARN=${WARN} FAIL=${FAIL}"
(( FAIL == 0 ))
