#!/usr/bin/env bash
# Add a new VPN client cleanly via 3x-ui v3.x API and print its subscription URL.

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/common.sh
source "${SCRIPT_DIR}/../lib/common.sh"

EMAIL=""
TOTAL_GB=0
EXPIRY_DAYS=0
LIMIT_IP=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --name|--email) EMAIL="${2:-}"; shift 2 ;;
    --gb) TOTAL_GB="${2:-0}"; shift 2 ;;
    --days) EXPIRY_DAYS="${2:-0}"; shift 2 ;;
    --limit-ip) LIMIT_IP="${2:-0}"; shift 2 ;;
    -h|--help)
      echo "Usage: sudo $0 --name alice [--gb 100] [--days 30] [--limit-ip 3]"
      exit 0
      ;;
    *) die "Unknown argument: $1" ;;
  esac
done

require_root
[[ -n "$EMAIL" ]] || die "--name is required."
[[ "$TOTAL_GB" =~ ^[0-9]+$ ]] || die "--gb must be an integer."
[[ "$EXPIRY_DAYS" =~ ^[0-9]+$ ]] || die "--days must be an integer."
[[ "$LIMIT_IP" =~ ^[0-9]+$ ]] || die "--limit-ip must be an integer."
[[ -f "$XUIDB" ]] || die "${XUIDB} not found."

python3 - "$SCRIPT_DIR/../lib" "$EMAIL" "$TOTAL_GB" "$EXPIRY_DAYS" "$LIMIT_IP" <<'PY'
import secrets
import sys
import time
import uuid

lib_dir, email, gb_s, days_s, limit_ip_s = sys.argv[1:6]
sys.path.insert(0, lib_dir)

from xui_api import (
    XUIDB,
    XUI_BIN,
    XuiClient,
    cleanup_temp_api_token,
    create_temp_api_token,
    get_panel_connection_info,
)

TOKEN_NAME = "cascade-add-client"
info = get_panel_connection_info(XUIDB)
token = create_temp_api_token(TOKEN_NAME, XUI_BIN)
api = XuiClient(info["base_url"], token, host_header=info["host_header"])

try:
    inbounds = api.get("/panel/api/inbounds/list").get("obj") or []
    enabled_ids = [ib["id"] for ib in inbounds if ib.get("enable") and ib.get("protocol") == "vless"]
    if not enabled_ids:
        enabled_ids = [ib["id"] for ib in inbounds if ib.get("enable")]
    if not enabled_ids:
        raise RuntimeError("No enabled inbound found in 3x-ui.")

    client_uuid = str(uuid.uuid4())
    sub_id = secrets.token_hex(8)
    total_bytes = int(gb_s) * (1024 ** 3)
    expiry_ms = int((time.time() + int(days_s) * 86400) * 1000) if int(days_s) > 0 else 0

    payload = {
        "client": {
            "id": client_uuid,
            "email": email,
            "enable": True,
            "flow": "",
            "limitIp": int(limit_ip_s),
            "totalGB": total_bytes,
            "expiryTime": expiry_ms,
            "subId": sub_id,
            "comment": "added via 3xui-cascade",
        },
        "inboundIds": enabled_ids,
    }
    api.post_json("/panel/api/clients/add", payload)

    sub_uri = info["sub_uri"]
    if sub_uri:
        sub_url = sub_uri.rstrip("/") + "/" + sub_id
    elif info["sub_domain"]:
        sub_url = f"https://{info['sub_domain']}/{info['sub_path'].strip('/')}/{sub_id}"
    else:
        sub_url = f"<configure subURI in 3x-ui>/{sub_id}"

    print(f"Client : {email}")
    print(f"UUID   : {client_uuid}")
    print(f"Sub ID : {sub_id}")
    print(f"Sub URL: {sub_url}")
finally:
    cleanup_temp_api_token(api, TOKEN_NAME)
PY
