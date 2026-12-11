#!/usr/bin/env bash
# Add a secondary/backup foreign VLESS+XHTTP exit node into 3x-ui observatory & out-balancer via API.

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
source "${SCRIPT_DIR}/../lib/common.sh"

TAG=""
DOMAIN=""
XHTTP_PATH=""
UUID=""
FP="firefox"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag) TAG="${2:-}"; shift 2 ;;
    --domain) DOMAIN="${2:-}"; shift 2 ;;
    --path) XHTTP_PATH="${2:-}"; shift 2 ;;
    --uuid) UUID="${2:-}"; shift 2 ;;
    --fp) FP="${2:-}"; shift 2 ;;
    -h|--help)
      echo "Usage: sudo $0 --tag exit-fi --domain fi.example.com --path /xhttp --uuid <UUID> [--fp firefox]"
      exit 0
      ;;
    *) die "Unknown argument: $1" ;;
  esac
done

require_root
[[ -n "$TAG" ]] || die "--tag is required."
validate_domain "$DOMAIN" || die "Valid --domain is required."
[[ -n "$XHTTP_PATH" ]] || die "--path is required."
XHTTP_PATH=$(normalize_path_slash "$XHTTP_PATH")
validate_uuid "$UUID" || die "Valid --uuid is required."
[[ -f "$XUIDB" ]] || die "${XUIDB} not found."

backup_state "add_exit_${TAG}"

python3 - "$SCRIPT_DIR/../lib" "$TAG" "$DOMAIN" "$XHTTP_PATH" "$UUID" "$FP" <<'PY'
import json
import sys

lib_dir, tag, domain, xhttp_path, client_uuid, fp = sys.argv[1:7]
sys.path.insert(0, lib_dir)

from xui_api import (
    XUIDB,
    XUI_BIN,
    XuiClient,
    build_exit_outbound,
    build_xray_template,
    cleanup_temp_api_token,
    create_temp_api_token,
    get_panel_connection_info,
)

TOKEN_NAME = "cascade-add-exit"
info = get_panel_connection_info(XUIDB)
token = create_temp_api_token(TOKEN_NAME, XUI_BIN)
api = XuiClient(info["base_url"], token, host_header=info["host_header"])

try:
    xray_resp = api.post_json("/panel/api/xray/", {}).get("obj") or {}
    tpl = json.loads(xray_resp.get("xraySetting") or "{}")
    inbounds = api.get("/panel/api/inbounds/list").get("obj") or []
    active_tags = [ib["tag"] for ib in inbounds if ib.get("enable") and ib.get("tag")]

    new_out = build_exit_outbound(tag, domain, xhttp_path, client_uuid, fp)
    new_tpl = build_xray_template("entry", active_tags, new_out, base_tpl=tpl)

    api.post_form("/panel/api/xray/update", {"xraySetting": json.dumps(new_tpl, indent=2, ensure_ascii=False)})
    api.post_json("/panel/api/server/restartXrayService", {})
    print(f"Added backup exit '{tag}' ({domain}:443 {xhttp_path}) to outbounds, observatory, and out-balancer.")
finally:
    cleanup_temp_api_token(api, TOKEN_NAME)
PY

log_ok "Backup exit '${TAG}' active."
