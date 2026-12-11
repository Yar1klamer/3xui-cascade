#!/usr/bin/env python3
"""
Shared API client, CLI token helper, and Xray config builders for 3xui-cascade.
Compatible with MHSanaei/3x-ui v3.x (verified against v3.12.0).
"""

from __future__ import annotations

import json
import os
import sqlite3
import ssl
import subprocess
import time
import urllib.error
import urllib.parse
import urllib.request

XUIDB = os.environ.get("CASCADE_XUIDB", "/etc/x-ui/x-ui.db")
XUI_BIN = os.environ.get("CASCADE_XUI_BIN", "/usr/local/x-ui/x-ui")
DEFAULT_TOKEN_NAME = "cascade-provisioner"

CLASH_RU_RULES = """\
rules:
  - DOMAIN-SUFFIX,ru,DIRECT
  - DOMAIN-SUFFIX,su,DIRECT
  - DOMAIN-SUFFIX,xn--p1ai,DIRECT
  - DOMAIN-KEYWORD,yandex,DIRECT
  - DOMAIN-KEYWORD,vk.com,DIRECT
  - DOMAIN-KEYWORD,gosuslugi,DIRECT
  - DOMAIN-KEYWORD,sberbank,DIRECT
  - DOMAIN-KEYWORD,tbank,DIRECT
  - DOMAIN-KEYWORD,ozon,DIRECT
  - DOMAIN-KEYWORD,wildberries,DIRECT
  - GEOIP,PRIVATE,DIRECT,no-resolve
  - GEOIP,RU,DIRECT,no-resolve
  - MATCH,PROXY
"""


class XuiClient:
    def __init__(self, base_url: str, token: str, host_header: str = ""):
        self.base_url = base_url.rstrip("/")
        self.token = token
        self.host_header = host_header
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        self._opener = urllib.request.build_opener(urllib.request.HTTPSHandler(context=ctx))

    def _request(self, method: str, path: str, body=None, form_data: dict | None = None):
        url = f"{self.base_url}{path}"
        headers = {
            "Authorization": f"Bearer {self.token}",
            "Accept": "application/json",
        }
        if self.host_header:
            headers["Host"] = self.host_header
        data = None
        if form_data is not None:
            data = urllib.parse.urlencode(form_data).encode("utf-8")
            headers["Content-Type"] = "application/x-www-form-urlencoded"
        elif body is not None:
            data = json.dumps(body, ensure_ascii=False).encode("utf-8")
            headers["Content-Type"] = "application/json"

        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        try:
            with self._opener.open(req, timeout=20) as resp:
                raw = resp.read().decode("utf-8", "replace")
                return json.loads(raw) if raw.strip() else {"success": True}
        except urllib.error.HTTPError as e:
            err_body = e.read().decode("utf-8", "replace")
            raise RuntimeError(f"API {method} {path} HTTP {e.code}: {err_body}") from e

    def get(self, path: str):
        return self._request("GET", path)

    def post_json(self, path: str, payload=None):
        res = self._request("POST", path, body=payload if payload is not None else {})
        if not res.get("success", False):
            raise RuntimeError(f"API POST {path} failed: {res.get('msg')} ({res})")
        return res

    def post_form(self, path: str, form_data: dict):
        res = self._request("POST", path, form_data=form_data)
        if not res.get("success", False):
            raise RuntimeError(f"API POST {path} (form) failed: {res.get('msg')} ({res})")
        return res


def run_cmd(cmd: list[str], check: bool = True) -> str:
    p = subprocess.run(cmd, capture_output=True, text=True)
    if check and p.returncode != 0:
        raise RuntimeError(f"Command failed ({' '.join(cmd)}): {p.stderr or p.stdout}")
    return p.stdout


def wait_port(host: str, port: int, timeout: int = 30):
    import socket
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            with socket.create_connection((host, port), timeout=1):
                return True
        except OSError:
            time.sleep(0.5)
    raise RuntimeError(f"Timed out waiting for {host}:{port}")


def db_get_all_settings(db_path: str = XUIDB) -> dict[str, str]:
    conn = sqlite3.connect(db_path)
    rows = conn.execute("SELECT key, value FROM settings").fetchall()
    conn.close()
    return {k: (v if v is not None else "") for k, v in rows}


def get_panel_connection_info(db_path: str = XUIDB) -> dict[str, str]:
    s = db_get_all_settings(db_path)
    port = s.get("webPort") or "2053"
    base_path = (s.get("webBasePath") or "/").rstrip("/")
    use_https = bool((s.get("webCertFile") or "").strip() and (s.get("webKeyFile") or "").strip())
    scheme = "https" if use_https else "http"
    return {
        "scheme": scheme,
        "port": port,
        "base_url": f"{scheme}://127.0.0.1:{port}{base_path}",
        "host_header": (s.get("webDomain") or "").strip(),
        "sub_uri": (s.get("subURI") or "").strip(),
        "sub_domain": (s.get("subDomain") or "").strip(),
        "sub_path": (s.get("subPath") or "/").strip(),
    }


def parse_api_token_output(out: str) -> str:
    """Parse output of `x-ui setting -getApiToken -tokenName ... -tokenScope admin`."""
    for line in out.splitlines():
        s = line.strip()
        for prefix in ("apiToken:", "Token:"):
            if s.startswith(prefix):
                tok = s.split(prefix, 1)[1].strip()
                if tok:
                    return tok
    for line in reversed(out.splitlines()):
        s = line.strip()
        if s and " " not in s and len(s) >= 24:
            return s
    raise RuntimeError(f"Unable to parse API token from x-ui CLI output:\n{out}")


def create_temp_api_token(token_name: str = DEFAULT_TOKEN_NAME, xui_bin: str = XUI_BIN) -> str:
    out = run_cmd([xui_bin, "setting", "-getApiToken", "-tokenName", token_name, "-tokenScope", "admin"])
    return parse_api_token_output(out)


def cleanup_temp_api_token(api: XuiClient, token_name: str = DEFAULT_TOKEN_NAME):
    try:
        res = api.get("/panel/api/setting/apiTokens")
        for tok in res.get("obj") or []:
            if tok.get("name") == token_name:
                api.post_json(
                    f"/panel/api/setting/apiTokens/delete/{tok['id']}",
                    {"expectedScope": tok.get("scope") or "admin"},
                )
    except Exception:
        pass


def build_xhttp_stream_settings(xhttp_path: str) -> str:
    obj = {
        "network": "xhttp",
        "security": "none",
        "externalProxy": [],
        "xhttpSettings": {
            "host": "",
            "path": xhttp_path,
            "mode": "auto",
            "noSSEHeader": False,
            "scMaxBufferedPosts": 30,
            "scMaxEachPostBytes": 1000000,
            "scStreamUpServerSecs": "20-80",
            "xPaddingBytes": "100-1000",
            "xmux": {
                "cMaxReuseTimes": "64-128",
                "hKeepAlivePeriod": 0,
                "hMaxRequestTimes": "600-900",
                "hMaxReusableSecs": "1800-3000",
                "maxConcurrency": "16-32",
                "maxConnections": 0,
            },
        },
        "sockopt": {
            "acceptProxyProtocol": False,
            "trustedXForwardedFor": ["X-Real-IP"],
        },
    }
    return json.dumps(obj, indent=2, ensure_ascii=False)


def build_exit_outbound(tag: str, domain: str, path: str, client_uuid: str, fp: str = "firefox") -> dict:
    return {
        "tag": tag,
        "protocol": "vless",
        "settings": {
            "vnext": [
                {
                    "address": domain,
                    "port": 443,
                    "users": [{"id": client_uuid, "encryption": "none"}],
                }
            ]
        },
        "streamSettings": {
            "network": "xhttp",
            "security": "tls",
            "tlsSettings": {
                "serverName": domain,
                "alpn": ["h2"],
                "fingerprint": fp,
                "allowInsecure": False,
            },
            "xhttpSettings": {
                "path": path,
                "mode": "auto",
                "extra": {
                    "xPaddingBytes": "100-1000",
                    "xmux": {
                        "cMaxReuseTimes": "64-128",
                        "hKeepAlivePeriod": 0,
                        "hMaxRequestTimes": "600-900",
                        "hMaxReusableSecs": "1800-3000",
                        "maxConcurrency": "16-32",
                        "maxConnections": 0,
                    },
                },
            },
        },
    }


def build_xray_template(
    mode: str,
    inbound_tags: list[str],
    exit_outbound: dict | None = None,
    base_tpl: dict | None = None,
    has_ru_geosite: bool | None = None,
    has_ru_geoip: bool | None = None,
) -> dict:
    tpl = dict(base_tpl) if isinstance(base_tpl, dict) else {}
    tpl.setdefault("log", {"access": "none", "dnsLog": False, "error": "", "loglevel": "warning", "maskAddress": ""})
    tpl.setdefault("api", {"services": ["HandlerService", "LoggerService", "StatsService"], "tag": "api"})
    tpl.setdefault("stats", {})
    tpl.setdefault(
        "policy",
        {
            "levels": {"0": {"statsUserDownlink": True, "statsUserUplink": True}},
            "system": {
                "statsInboundDownlink": True,
                "statsInboundUplink": True,
                "statsOutboundDownlink": True,
                "statsOutboundUplink": True,
            },
        },
    )

    old_outbounds = [o for o in tpl.get("outbounds", []) if isinstance(o, dict)]
    foreign_outs = [
        o
        for o in old_outbounds
        if o.get("tag") not in ("direct", "blocked", "block")
        and not (exit_outbound and o.get("tag") == exit_outbound.get("tag"))
    ]

    direct_out = {"protocol": "freedom", "settings": {"domainStrategy": "AsIs"}, "tag": "direct"}
    blocked_out = {"protocol": "blackhole", "settings": {}, "tag": "blocked"}

    if mode in ("exit", "standalone"):
        tpl["outbounds"] = [direct_out, blocked_out]
        tpl.pop("observatory", None)
        tpl["routing"] = {
            "domainStrategy": "AsIs",
            "rules": [
                {"type": "field", "ip": ["geoip:private"], "outboundTag": "blocked"},
                {"type": "field", "protocol": ["bittorrent"], "outboundTag": "blocked"},
            ],
        }
        return tpl

    outbounds = [direct_out, blocked_out]
    if exit_outbound:
        if exit_outbound.get("tag") == "exit-primary" or not foreign_outs:
            outbounds.append(exit_outbound)
            outbounds.extend(foreign_outs)
        else:
            outbounds.extend(foreign_outs)
            outbounds.append(exit_outbound)
    else:
        outbounds.extend(foreign_outs)
    tpl["outbounds"] = outbounds

    foreign_tags = [o["tag"] for o in outbounds if o.get("tag") not in ("direct", "blocked", "block") and o.get("tag")]
    if foreign_tags:
        tpl["observatory"] = {
            "subjectSelector": foreign_tags,
            "probeURL": "https://www.gstatic.com/generate_204",
            "probeInterval": "30s",
            "enableConcurrency": False,
        }
        balancers = [
            {
                "tag": "out-balancer",
                "selector": foreign_tags,
                "strategy": {"type": "leastPing"},
                "fallbackTag": foreign_tags[0],
            }
        ]
    else:
        tpl.pop("observatory", None)
        balancers = []

    if has_ru_geosite is None:
        has_ru_geosite = os.path.exists("/usr/local/x-ui/bin/geosite_RU.dat")
    if has_ru_geoip is None:
        has_ru_geoip = os.path.exists("/usr/local/x-ui/bin/geoip_RU.dat")

    ru_domains = [
        "geosite:category-gov-ru",
        "geosite:yandex",
        "geosite:vk",
        "regexp:\\.ru$",
        "regexp:\\.su$",
        "regexp:\\.xn--p1ai$",
    ]
    if has_ru_geosite:
        ru_domains.append("ext:geosite_RU.dat:ru-all")

    ru_ips = ["geoip:ru"]
    if has_ru_geoip:
        ru_ips.append("ext:geoip_RU.dat:ru-whitelist")

    rules = [
        {"type": "field", "ip": ["geoip:private"], "outboundTag": "blocked"},
        {"type": "field", "protocol": ["bittorrent"], "outboundTag": "blocked"},
        {"type": "field", "domain": ru_domains, "outboundTag": "direct"},
        {"type": "field", "ip": ru_ips, "outboundTag": "direct"},
    ]

    if foreign_tags:
        route_rule = {"type": "field", "network": "tcp,udp", "balancerTag": "out-balancer"}
        if inbound_tags:
            route_rule["inboundTag"] = inbound_tags
        rules.append(route_rule)

    tpl["routing"] = {
        "domainStrategy": "IPIfNonMatch",
        "balancers": balancers,
        "rules": rules,
    }
    return tpl
