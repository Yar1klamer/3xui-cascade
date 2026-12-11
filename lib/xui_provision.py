#!/usr/bin/env python3
"""
3xui-cascade provisioner for MHSanaei/3x-ui v3.x (verified against v3.12.0).

Uses 3x-ui's official Bearer API token + REST endpoints so GORM normalized tables
(inbounds, clients, client_inbounds, client_traffics, hosts) stay 100% consistent.
"""

import argparse
import json
import os
import secrets
import sys
import uuid

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
if SCRIPT_DIR not in sys.path:
    sys.path.insert(0, SCRIPT_DIR)

from xui_api import (
    XUIDB,
    XUI_BIN,
    CLASH_RU_RULES,
    XuiClient,
    build_exit_outbound,
    build_xhttp_stream_settings,
    build_xray_template,
    cleanup_temp_api_token,
    create_temp_api_token,
    db_get_all_settings,
    run_cmd,
    wait_port,
)

PROVISION_TOKEN = "cascade-provisioner"


def extract_legacy_proxy_spec(inbound: dict) -> dict | None:
    """Return nginx reverse-proxy metadata for active legacy WS/gRPC inbounds during --mode patch."""
    try:
        st = json.loads(inbound.get("streamSettings") or "{}")
    except json.JSONDecodeError:
        return None
    net = st.get("network")
    port = inbound.get("port")
    if not port or port <= 0:
        return None
    if net == "ws":
        path = (st.get("wsSettings") or {}).get("path") or ""
        if path:
            return {"network": "ws", "port": port, "path": path}
    elif net == "grpc":
        svc = (st.get("grpcSettings") or {}).get("serviceName") or ""
        if svc:
            return {"network": "grpc", "port": port, "path": svc}
    return None


def provision(args):
    cert_full = f"/etc/letsencrypt/live/{args.domain}/fullchain.pem"
    cert_key = f"/etc/letsencrypt/live/{args.domain}/privkey.pem"

    run_cmd([
        XUI_BIN, "setting",
        "-listenIP", "127.0.0.1",
        "-port", str(args.panel_port),
        "-webBasePath", args.panel_path,
    ])
    run_cmd([XUI_BIN, "cert", "-webCert", cert_full, "-webCertKey", cert_key])
    run_cmd(["systemctl", "restart", "x-ui"])
    wait_port("127.0.0.1", args.panel_port, timeout=30)

    db_settings = db_get_all_settings(XUIDB)
    host_hdr = (db_settings.get("webDomain") or "").strip()

    token = create_temp_api_token(PROVISION_TOKEN, XUI_BIN)
    base_url = f"https://127.0.0.1:{args.panel_port}{args.panel_path.rstrip('/')}"
    api = XuiClient(base_url, token, host_header=host_hdr)

    try:
        all_settings = api.post_json("/panel/api/setting/all").get("obj") or {}
        sub_dir = args.sub_path.strip("/")
        is_ru_routing = args.mode in ("entry", "patch")

        all_settings.update({
            "webDomain": "",
            "subEnable": True,
            "subListen": "127.0.0.1",
            "subPort": args.sub_port,
            "subPath": args.sub_path,
            "subCertFile": "",
            "subKeyFile": "",
            "subDomain": args.domain,
            "subURI": f"https://{args.domain}/{sub_dir}/",
            "subTitle": f"{args.domain} ({args.mode})",
            "subUpdates": 12,
            "subClashAutoDetect": True,
            "subClashEnableRouting": is_ru_routing,
            "subClashRules": CLASH_RU_RULES if is_ru_routing else (all_settings.get("subClashRules") or ""),
            "subJsonEnable": True,
            "subJsonAutoDetect": True,
            "subEnableRouting": is_ru_routing,
            "timeLocation": all_settings.get("timeLocation") or "Europe/Moscow",
        })
        api.post_json("/panel/api/setting/update", all_settings)
        # Clear webDomain host restriction on localhost calls now that nginx owns public Host
        api.host_header = ""

        inbounds = api.get("/panel/api/inbounds/list").get("obj") or []
        uds_listen = f"{args.uds_path},0666"
        sniffing_json = json.dumps({
            "enabled": True,
            "destOverride": ["http", "tls", "quic", "fakedns"],
            "metadataOnly": False,
            "routeOnly": False,
        })

        target_inbound = None
        for ib in inbounds:
            if ib.get("listen") == uds_listen or "uds2023.sock" in (ib.get("listen") or ""):
                target_inbound = ib
                break

        client_uuid = args.client_uuid or str(uuid.uuid4())
        sub_id = secrets.token_hex(8)
        default_email = "ru-bridge" if args.mode == "exit" else "user-01"
        legacy_proxies = []
        detected_xhttp_path = args.xhttp_path

        if args.mode == "patch":
            for ib in inbounds:
                if not ib.get("enable"):
                    continue
                payload = dict(ib)
                payload["sniffing"] = sniffing_json
                st = json.loads(ib.get("streamSettings") or "{}")
                if "uds2023.sock" in (ib.get("listen") or ""):
                    st["sockopt"] = {"acceptProxyProtocol": False, "trustedXForwardedFor": ["X-Real-IP"]}
                    payload["streamSettings"] = json.dumps(st, indent=2, ensure_ascii=False)
                    detected_xhttp_path = (st.get("xhttpSettings") or {}).get("path") or detected_xhttp_path
                elif st.get("network") in ("ws", "grpc"):
                    # Keep legacy migration ports off 0.0.0.0 behind nginx
                    if (payload.get("listen") or "") in ("", "0.0.0.0", "::"):
                        payload["listen"] = "127.0.0.1"
                    spec = extract_legacy_proxy_spec(payload)
                    if spec:
                        legacy_proxies.append(spec)
                api.post_json(f"/panel/api/inbounds/update/{ib['id']}", payload)

                # Align HostGroup fingerprint if requested
                if args.fp:
                    existing_hosts = api.get(f"/panel/api/hosts/byInbound/{ib['id']}").get("obj") or []
                    for hg in existing_hosts:
                        gid = hg.get("groupId")
                        if gid and hg.get("fingerprint") != args.fp:
                            hg["fingerprint"] = args.fp
                            api.post_json(f"/panel/api/hosts/update/{gid}", hg)

            if target_inbound:
                ib_clients = json.loads(target_inbound.get("settings") or "{}").get("clients", [])
                if ib_clients:
                    client_uuid = ib_clients[0].get("id") or client_uuid
                    sub_id = ib_clients[0].get("subId") or sub_id
        else:
            for ib in inbounds:
                if ib.get("enable") and (not target_inbound or ib["id"] != target_inbound["id"]):
                    api.post_json(f"/panel/api/inbounds/setEnable/{ib['id']}", {"enable": False})

            stream_json = build_xhttp_stream_settings(args.xhttp_path)
            if target_inbound:
                was_enabled = bool(target_inbound.get("enable"))
                target_inbound["enable"] = True
                target_inbound["listen"] = uds_listen
                target_inbound["port"] = 0
                target_inbound["protocol"] = "vless"
                target_inbound["streamSettings"] = stream_json
                target_inbound["sniffing"] = sniffing_json
                res = api.post_json(f"/panel/api/inbounds/update/{target_inbound['id']}", target_inbound)
                target_inbound = res.get("obj") or target_inbound
                if not was_enabled:
                    api.post_json(f"/panel/api/inbounds/setEnable/{target_inbound['id']}", {"enable": True})
            else:
                new_ib = {
                    "up": 0,
                    "down": 0,
                    "total": 0,
                    "remark": f"cascade-{args.mode}-xhttp",
                    "enable": True,
                    "expiryTime": 0,
                    "listen": uds_listen,
                    "port": 0,
                    "protocol": "vless",
                    "settings": json.dumps({"clients": [], "decryption": "none", "fallbacks": []}),
                    "streamSettings": stream_json,
                    "sniffing": sniffing_json,
                }
                res = api.post_json("/panel/api/inbounds/add", new_ib)
                target_inbound = res.get("obj") or {}

            ib_id = target_inbound["id"]
            ib_clients = json.loads(target_inbound.get("settings") or "{}").get("clients", [])
            if not ib_clients:
                client_payload = {
                    "client": {
                        "id": client_uuid,
                        "email": default_email,
                        "enable": True,
                        "flow": "",
                        "limitIp": 0,
                        "totalGB": 0,
                        "expiryTime": 0,
                        "subId": sub_id,
                        "comment": f"cascade {args.mode}",
                    },
                    "inboundIds": [ib_id],
                }
                api.post_json("/panel/api/clients/add", client_payload)
            else:
                client_uuid = ib_clients[0].get("id") or client_uuid
                sub_id = ib_clients[0].get("subId") or sub_id

            existing_hosts = api.get(f"/panel/api/hosts/byInbound/{ib_id}").get("obj") or []
            host_payload = {
                "inboundIds": [ib_id],
                "hosts": [args.domain],
                "remark": f"{args.domain} XHTTP",
                "port": 443,
                "security": "tls",
                "sni": args.domain,
                "alpn": ["h2"],
                "fingerprint": args.fp,
                "mihomoX25519": True,
            }
            if existing_hosts:
                gid = existing_hosts[0].get("groupId")
                if gid:
                    api.post_json(f"/panel/api/hosts/update/{gid}", host_payload)
            else:
                api.post_json("/panel/api/hosts/add", host_payload)

        inbounds_after = api.get("/panel/api/inbounds/list").get("obj") or []
        active_tags = [ib["tag"] for ib in inbounds_after if ib.get("enable") and ib.get("tag")]

        xray_resp = api.post_json("/panel/api/xray/", {}).get("obj") or {}
        try:
            base_tpl = json.loads(xray_resp.get("xraySetting") or "{}")
        except json.JSONDecodeError:
            base_tpl = {}

        exit_out = None
        if args.mode == "entry":
            exit_out = build_exit_outbound(
                "exit-primary", args.exit_domain, args.exit_path, args.exit_uuid, args.fp
            )

        effective_mode = args.mode
        if args.mode == "patch":
            has_foreign = any(
                o.get("tag") not in ("direct", "blocked", "block")
                for o in base_tpl.get("outbounds", [])
                if isinstance(o, dict)
            )
            effective_mode = "entry" if (args.exit_domain or has_foreign) else "standalone"

        new_tpl = build_xray_template(
            effective_mode,
            active_tags,
            exit_out,
            base_tpl=base_tpl,
        )
        api.post_form("/panel/api/xray/update", {"xraySetting": json.dumps(new_tpl, indent=2, ensure_ascii=False)})
        api.post_json("/panel/api/server/restartXrayService", {})

        summary = {
            "domain": args.domain,
            "mode": args.mode,
            "panel_url": f"https://{args.domain}{args.panel_path}",
            "sub_url": f"https://{args.domain}/{sub_dir}/{sub_id}",
            "xhttp_path": detected_xhttp_path,
            "client_uuid": client_uuid,
            "sub_id": sub_id,
            "active_tags": active_tags,
            "legacy_proxies": legacy_proxies,
        }
        print("CASCADE_SUMMARY_JSON=" + json.dumps(summary, ensure_ascii=False))
    finally:
        cleanup_temp_api_token(api, PROVISION_TOKEN)

    run_cmd(["systemctl", "restart", "x-ui"])


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--mode", required=True, choices=["standalone", "entry", "exit", "patch"])
    p.add_argument("--domain", required=True)
    p.add_argument("--xhttp-path", required=True)
    p.add_argument("--panel-port", type=int, required=True)
    p.add_argument("--panel-path", required=True)
    p.add_argument("--sub-port", type=int, required=True)
    p.add_argument("--sub-path", required=True)
    p.add_argument("--fp", default="firefox")
    p.add_argument("--uds-path", default="/dev/shm/uds2023.sock")
    p.add_argument("--client-uuid", default="")
    p.add_argument("--exit-domain", default="")
    p.add_argument("--exit-path", default="")
    p.add_argument("--exit-uuid", default="")
    provision(p.parse_args())


if __name__ == "__main__":
    main()
