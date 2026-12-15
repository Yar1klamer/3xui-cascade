#!/usr/bin/env bash
# Optionally install (or roll back) the White Lists tab build of 3x-ui.
# Read-only tab; replaces /usr/local/x-ui/x-ui with backup and automatic rollback.

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
source "${SCRIPT_DIR}/../lib/common.sh"

XUI_BIN="${XUI_BIN:-/usr/local/x-ui/x-ui}"
XUI_DB="${XUI_DB:-/etc/x-ui/x-ui.db}"
BACKUP_ROOT="${BACKUP_ROOT:-/root/cascade-backups}"

MODE=""
BINARY=""
URL=""
EXPECTED_SHA=""
ROLLBACK_DIR=""

usage() {
  cat <<USAGE
Usage:
  sudo $0 --binary /path/to/x-ui-wl
  sudo $0 --url https://.../x-ui-wl --sha256 <hex>
  sudo $0 --rollback /root/cascade-backups/wl-tab-<UTC>

Options:
  --binary PATH     Local x-ui binary with the White Lists tab
  --url URL         Download binary from URL (requires --sha256)
  --sha256 HEX      Expected SHA-256 of the binary
  --rollback DIR    Restore x-ui binary from a previous backup directory
  -h, --help        Show this help

Notes:
  - Existing 3x-ui installation is required.
  - Current binary is backed up to ${BACKUP_ROOT}/wl-tab-<UTC>/ before replacement.
  - If the panel does not answer after restart, the previous binary is restored automatically.
  - Run 'x-ui update' later? It will overwrite this custom build; reinstall the WL build after upgrades.
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --binary) MODE="install"; BINARY="${2:-}"; shift 2 ;;
    --url) MODE="install"; URL="${2:-}"; shift 2 ;;
    --sha256) EXPECTED_SHA="${2:-}"; shift 2 ;;
    --rollback) MODE="rollback"; ROLLBACK_DIR="${2:-}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown argument: $1 (use --help)" ;;
  esac
done

require_root
[[ -n "$MODE" ]] || { usage; die "Specify --binary, --url or --rollback."; }
[[ -x "$XUI_BIN" ]] || die "${XUI_BIN} not found — install 3x-ui first (e.g. ./install.sh)."
systemctl list-unit-files x-ui.service >/dev/null 2>&1 || die "x-ui.service not found."

panel_port() {
  python3 - "${XUI_DB}" <<'PY' 2>/dev/null || echo 2053
import sqlite3, sys
try:
    con = sqlite3.connect(sys.argv[1])
    row = con.execute("select value from settings where key='webPort'").fetchone()
    print(row[0] if row and str(row[0]).isdigit() else 2053)
except Exception:
    print(2053)
PY
}

wait_panel() {
  local port="$1" code="000" i
  for i in $(seq 1 25); do
    code="$(curl -ksS -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${port}/" 2>/dev/null || true)"
    if [[ "$code" =~ ^[234][0-9][0-9]$ ]]; then
      return 0
    fi
    sleep 1
  done
  log_warn "Panel did not answer on 127.0.0.1:${port} (last HTTP ${code:-none})."
  return 1
}

restore_binary() {
  local src="$1" port="$2"
  log_warn "Restoring previous x-ui binary from ${src}"
  systemctl stop x-ui || true
  install -m 0755 -o "$(stat -c '%u' "$XUI_BIN")" -g "$(stat -c '%g' "$XUI_BIN")" "$src" "$XUI_BIN"
  systemctl start x-ui || true
  if wait_panel "$port"; then
    log_ok "Previous x-ui binary restored; panel answers on 127.0.0.1:${port}."
  else
    log_err "Panel still not answering after rollback — check: journalctl -u x-ui -n 80 --no-pager"
  fi
}

if [[ "$MODE" == "rollback" ]]; then
  [[ -n "$ROLLBACK_DIR" && -f "${ROLLBACK_DIR}/x-ui.bin" ]] || die "--rollback directory must contain x-ui.bin"
  PORT="$(panel_port)"
  systemctl stop x-ui || true
  install -m 0755 "$XUI_BIN" "${ROLLBACK_DIR}/x-ui.current.bin.bak"
  install -m 0755 -o "$(stat -c '%u' "$XUI_BIN")" -g "$(stat -c '%g' "$XUI_BIN")" "${ROLLBACK_DIR}/x-ui.bin" "$XUI_BIN"
  systemctl daemon-reload
  systemctl start x-ui || true
  wait_panel "$PORT" || die "Panel did not start after rollback; backup is in ${ROLLBACK_DIR}/x-ui.bin"
  log_ok "Rolled back x-ui binary from ${ROLLBACK_DIR}. SHA-256: $(sha256sum "$XUI_BIN" | awk '{print $1}')"
  exit 0
fi

TMP_DIR="$(mktemp -d /tmp/xui-wl-install.XXXXXX)"
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT

SRC_BIN=""
if [[ -n "$BINARY" ]]; then
  [[ -f "$BINARY" ]] || die "Binary not found: $BINARY"
  SRC_BIN="$TMP_DIR/x-ui.new"
  cp -f "$BINARY" "$SRC_BIN"
elif [[ -n "$URL" ]]; then
  [[ "$URL" =~ ^https:// ]] || die "--url must be an https:// URL"
  [[ -n "$EXPECTED_SHA" ]] || die "--sha256 is required when using --url"
  log_info "Downloading ${URL}"
  curl -fL --proto '=https' --tlsv1.2 --max-time 300 -o "$TMP_DIR/x-ui.new" "$URL" || die "Download failed."
  SRC_BIN="$TMP_DIR/x-ui.new"
else
  die "Specify --binary or --url."
fi

chmod 0755 "$SRC_BIN"
NEW_SHA="$(sha256sum "$SRC_BIN" | awk '{print $1}')"
if [[ -n "$EXPECTED_SHA" ]]; then
  EXPECTED_SHA="$(printf '%s' "$EXPECTED_SHA" | tr 'A-F' 'a-f')"
  [[ "$NEW_SHA" == "$EXPECTED_SHA" ]] || die "SHA-256 mismatch: got ${NEW_SHA}, expected ${EXPECTED_SHA}"
fi

grep -aq 'panel/api/wl/servers' "$SRC_BIN" || die "File does not look like a WL-tab build (marker 'panel/api/wl/servers' not found)."
if ! grep -aq 'XUI_WL_STATUS_DIR' "$SRC_BIN"; then
  log_warn "Marker XUI_WL_STATUS_DIR not found in binary; continuing (different build?)."
fi

TS="$(date -u +%Y%m%d-%H%M%S)"
BACKUP_DIR="${BACKUP_ROOT}/wl-tab-${TS}"
mkdir -p "$BACKUP_DIR"
cp -p "$XUI_BIN" "${BACKUP_DIR}/x-ui.bin"
sha256sum "${BACKUP_DIR}/x-ui.bin" > "${BACKUP_DIR}/x-ui.bin.sha256"
systemctl cat x-ui > "${BACKUP_DIR}/x-ui.service" 2>/dev/null || true
log_info "Backup saved: ${BACKUP_DIR} (old SHA-256: $(sha256sum "${BACKUP_DIR}/x-ui.bin" | awk '{print $1}'))"

PORT="$(panel_port)"
OWNER="$(stat -c '%u:%g' "$XUI_BIN")"
log_info "Stopping x-ui…"
systemctl stop x-ui || true
install -m 0755 -o "${OWNER%%:*}" -g "${OWNER##*:}" "$SRC_BIN" "$XUI_BIN"
log_info "Starting x-ui…"
systemctl start x-ui || true

if wait_panel "$PORT" && [[ "$(systemctl is-active x-ui || true)" == "active" ]]; then
  log_ok "WL-tab build installed. New SHA-256: ${NEW_SHA}"
  log_ok "Panel: http://127.0.0.1:${PORT}/ — menu item 'Белые списки' / White Lists"
  log_info "Rollback if needed: sudo $0 --rollback ${BACKUP_DIR}"
else
  log_err "x-ui failed health check after installing the new binary."
  restore_binary "${BACKUP_DIR}/x-ui.bin" "$PORT"
  die "Installation aborted; previous binary restored from ${BACKUP_DIR}."
fi
