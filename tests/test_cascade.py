#!/usr/bin/env python3
"""Offline unit & mock-API integration tests for 3xui-cascade."""

from __future__ import annotations

import http.server
import json
import os
import py_compile
import sqlite3
import subprocess
import sys
import tempfile
import threading
import unittest

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LIB_DIR = os.path.join(REPO_ROOT, "lib")
sys.path.insert(0, LIB_DIR)

import xui_api
import xui_provision


class TestSyntaxAndHelpers(unittest.TestCase):
    def test_bash_syntax_all_scripts(self):
        sh_files = []
        for root, _, files in os.walk(REPO_ROOT):
            for name in files:
                if name.endswith(".sh"):
                    sh_files.append(os.path.join(root, name))
        self.assertGreaterEqual(len(sh_files), 8)
        for path in sh_files:
            res = subprocess.run(["bash", "-n", path], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, f"bash -n failed for {path}: {res.stderr}")

    def test_python_compile_all_scripts(self):
        for root, _, files in os.walk(REPO_ROOT):
            for name in files:
                if name.endswith(".py"):
                    py_compile.compile(os.path.join(root, name), doraise=True)

    def test_parse_api_token_output(self):
        out = "2026/12/11 INFO init\napiToken: xui_live_test_token_1234567890abcdef\n"
        self.assertEqual(xui_api.parse_api_token_output(out), "xui_live_test_token_1234567890abcdef")

        legacy_out = "Token: abcdef0123456789abcdef0123456789\n"
        self.assertEqual(xui_api.parse_api_token_output(legacy_out), "abcdef0123456789abcdef0123456789")

    def test_xhttp_stream_settings(self):
        raw = xui_api.build_xhttp_stream_settings("/api/v2/stream")
        obj = json.loads(raw)
        self.assertEqual(obj["network"], "xhttp")
        self.assertEqual(obj["security"], "none")
        self.assertEqual(obj["xhttpSettings"]["path"], "/api/v2/stream")
        self.assertEqual(obj["xhttpSettings"]["mode"], "auto")
        self.assertEqual(obj["xhttpSettings"]["xmux"]["hMaxRequestTimes"], "600-900")
        self.assertEqual(obj["sockopt"], {"acceptProxyProtocol": False, "trustedXForwardedFor": ["X-Real-IP"]})

    def test_build_xray_template_modes(self):
        st = xui_api.build_xray_template("standalone", ["in-uds"], has_ru_geosite=False, has_ru_geoip=False)
        self.assertEqual([o["tag"] for o in st["outbounds"]], ["direct", "blocked"])
        self.assertNotIn("observatory", st)

        exit_out = xui_api.build_exit_outbound("exit-primary", "nl.example.com", "/hop", "11111111-1111-1111-1111-111111111111", "firefox")
        ent = xui_api.build_xray_template("entry", ["inbound-uds"], exit_out, has_ru_geosite=True, has_ru_geoip=True)
        self.assertEqual(ent["observatory"]["subjectSelector"], ["exit-primary"])
        self.assertEqual(ent["routing"]["balancers"][0]["strategy"]["type"], "leastPing")
        self.assertEqual(ent["routing"]["rules"][-1]["inboundTag"], ["inbound-uds"])
        self.assertEqual(ent["routing"]["rules"][-1]["balancerTag"], "out-balancer")
        self.assertIn("ext:geosite_RU.dat:ru-all", ent["routing"]["rules"][2]["domain"])

        backup_out = xui_api.build_exit_outbound("exit-fi", "fi.example.com", "/hop2", "22222222-2222-2222-2222-222222222222", "firefox")
        ent2 = xui_api.build_xray_template("entry", ["inbound-uds"], backup_out, base_tpl=ent, has_ru_geosite=True, has_ru_geoip=True)
        self.assertEqual(ent2["observatory"]["subjectSelector"], ["exit-primary", "exit-fi"])
        self.assertEqual(ent2["routing"]["balancers"][0]["selector"], ["exit-primary", "exit-fi"])

    def test_extract_legacy_proxy_spec(self):
        ws_ib = {"port": 42436, "streamSettings": json.dumps({"network": "ws", "wsSettings": {"path": "/ws42"}})}
        grpc_ib = {"port": 47167, "streamSettings": json.dumps({"network": "grpc", "grpcSettings": {"serviceName": "grpcSvc"}})}
        self.assertEqual(xui_provision.extract_legacy_proxy_spec(ws_ib), {"network": "ws", "port": 42436, "path": "/ws42"})
        self.assertEqual(xui_provision.extract_legacy_proxy_spec(grpc_ib), {"network": "grpc", "port": 47167, "path": "grpcSvc"})


class MockXuiState:
    def __init__(self):
        self.settings = {
            "webDomain": "old.example.com",
            "webListen": "127.0.0.1",
            "webPort": 38107,
            "webBasePath": "/adm/",
            "subEnable": False,
        }
        self.inbounds = [
            {
                "id": 1,
                "enable": False,
                "remark": "old-reality",
                "listen": "127.0.0.1",
                "port": 8443,
                "protocol": "vless",
                "tag": "inbound-8443",
                "settings": json.dumps({"clients": []}),
                "streamSettings": json.dumps({"network": "tcp", "security": "reality"}),
                "sniffing": json.dumps({"enabled": False}),
            }
        ]
        self.hosts_by_inbound = {}
        self.xray_setting = json.dumps({"outbounds": [{"tag": "direct", "protocol": "freedom"}]})
        self.tokens = [{"id": 9, "name": "cascade-provisioner", "scope": "admin"}]
        self.deleted_tokens = []
        self.clients_added = []
        self.restarted = False


class MockXuiHandler(http.server.BaseHTTPRequestHandler):
    state: MockXuiState = None  # type: ignore

    def log_message(self, format, *args):
        return

    def _send(self, code: int, obj: dict):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _check_auth(self):
        if self.headers.get("Authorization") != "Bearer test-bearer-token":
            self._send(401, {"success": False, "msg": "unauthorized"})
            return False
        wd = self.state.settings.get("webDomain") or ""
        if wd and self.headers.get("Host") != wd:
            self._send(403, {"success": False, "msg": "domain mismatch"})
            return False
        return True

    def do_GET(self):
        if not self._check_auth():
            return
        if self.path == "/adm/panel/api/inbounds/list":
            self._send(200, {"success": True, "obj": self.state.inbounds})
        elif self.path.startswith("/adm/panel/api/hosts/byInbound/"):
            ib_id = int(self.path.rsplit("/", 1)[-1])
            self._send(200, {"success": True, "obj": self.state.hosts_by_inbound.get(ib_id, [])})
        elif self.path == "/adm/panel/api/setting/apiTokens":
            self._send(200, {"success": True, "obj": self.state.tokens})
        else:
            self._send(404, {"success": False, "msg": f"unknown GET {self.path}"})

    def do_POST(self):
        if not self._check_auth():
            return
        ln = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(ln).decode("utf-8") if ln else ""
        ct = self.headers.get("Content-Type", "")
        data = json.loads(raw) if ("application/json" in ct and raw) else {}

        if self.path == "/adm/panel/api/setting/all":
            self._send(200, {"success": True, "obj": dict(self.state.settings)})
        elif self.path == "/adm/panel/api/setting/update":
            self.state.settings.update(data)
            self._send(200, {"success": True})
        elif self.path == "/adm/panel/api/inbounds/add":
            new_ib = dict(data)
            new_ib["id"] = len(self.state.inbounds) + 1
            new_ib["tag"] = f"inbound-{new_ib['listen']}:{new_ib['port']}"
            self.state.inbounds.append(new_ib)
            self._send(200, {"success": True, "obj": new_ib})
        elif self.path == "/adm/panel/api/clients/add":
            self.state.clients_added.append(data)
            self._send(200, {"success": True, "obj": {"applied": True}})
        elif self.path == "/adm/panel/api/hosts/add":
            for ib_id in data.get("inboundIds", []):
                hg = dict(data)
                hg["groupId"] = "hg-1"
                self.state.hosts_by_inbound[ib_id] = [hg]
            self._send(200, {"success": True})
        elif self.path == "/adm/panel/api/xray/":
            self._send(200, {"success": True, "obj": {"xraySetting": self.state.xray_setting}})
        elif self.path == "/adm/panel/api/xray/update":
            import urllib.parse
            form = urllib.parse.parse_qs(raw)
            self.state.xray_setting = form["xraySetting"][0]
            self._send(200, {"success": True})
        elif self.path == "/adm/panel/api/server/restartXrayService":
            self.state.restarted = True
            self._send(200, {"success": True})
        elif self.path.startswith("/adm/panel/api/setting/apiTokens/delete/"):
            self.state.deleted_tokens.append((self.path, data))
            self._send(200, {"success": True})
        else:
            self._send(404, {"success": False, "msg": f"unknown POST {self.path}"})


class TestMockApiFlow(unittest.TestCase):
    def test_mock_api_token_host_header_and_cleanup(self):
        state = MockXuiState()
        MockXuiHandler.state = state
        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), MockXuiHandler)
        port = srv.server_address[1]
        th = threading.Thread(target=srv.serve_forever, daemon=True)
        th.start()

        try:
            with tempfile.NamedTemporaryFile(suffix=".db") as db_f:
                conn = sqlite3.connect(db_f.name)
                conn.execute("CREATE TABLE settings (key TEXT, value TEXT)")
                conn.executemany(
                    "INSERT INTO settings VALUES (?, ?)",
                    [
                        ("webPort", str(port)),
                        ("webBasePath", "/adm/"),
                        ("webDomain", "old.example.com"),
                        ("webCertFile", ""),
                        ("webKeyFile", ""),
                    ],
                )
                conn.commit()
                conn.close()

                info = xui_api.get_panel_connection_info(db_f.name)
                self.assertEqual(info["scheme"], "http")
                self.assertEqual(info["host_header"], "old.example.com")

                api = xui_api.XuiClient(info["base_url"], "test-bearer-token", host_header=info["host_header"])
                settings = api.post_json("/panel/api/setting/all")["obj"]
                settings["webDomain"] = ""
                settings["subEnable"] = True
                api.post_json("/panel/api/setting/update", settings)
                api.host_header = ""

                new_ib = api.post_json(
                    "/panel/api/inbounds/add",
                    {
                        "enable": True,
                        "listen": "/dev/shm/uds2023.sock,0666",
                        "port": 0,
                        "protocol": "vless",
                        "settings": json.dumps({"clients": [], "decryption": "none"}),
                        "streamSettings": xui_api.build_xhttp_stream_settings("/x1"),
                    },
                )["obj"]
                api.post_json(
                    "/panel/api/clients/add",
                    {"client": {"id": "11111111-1111-1111-1111-111111111111", "email": "alice"}, "inboundIds": [new_ib["id"]]},
                )
                api.post_json(
                    "/panel/api/hosts/add",
                    {"inboundIds": [new_ib["id"]], "hosts": ["ru.example.com"], "port": 443, "security": "tls", "alpn": ["h2"], "fingerprint": "firefox"},
                )
                tpl = xui_api.build_xray_template("standalone", [new_ib["tag"]], has_ru_geosite=False, has_ru_geoip=False)
                api.post_form("/panel/api/xray/update", {"xraySetting": json.dumps(tpl)})
                api.post_json("/panel/api/server/restartXrayService", {})
                xui_api.cleanup_temp_api_token(api, "cascade-provisioner")

                self.assertTrue(state.restarted)
                self.assertEqual(len(state.clients_added), 1)
                self.assertEqual(state.hosts_by_inbound[new_ib["id"]][0]["fingerprint"], "firefox")
                self.assertEqual(state.deleted_tokens[0][1], {"expectedScope": "admin"})
        finally:
            srv.shutdown()
            srv.server_close()


class TestWlTabIntegration(unittest.TestCase):
    """Optional White Lists tab assets stay offline-safe and documented."""

    def test_wl_docs_and_script_present(self):
        wl_doc = os.path.join(REPO_ROOT, "WL-TAB.md")
        self.assertTrue(os.path.isfile(wl_doc))
        with open(wl_doc, encoding="utf-8") as fh:
            doc = fh.read()
        for needle in (
            "Yar1klamer/3x-ui",
            "Yar1klamer/wl-checker",
            "XUI_WL_STATUS_DIR",
            "wl_status.json",
            "wl_remote_status.json",
            "wl_freshness.json",
            "x-ui update",
            "/panel/api/wl/servers",
        ):
            self.assertIn(needle, doc)

        with open(os.path.join(REPO_ROOT, "README.md"), encoding="utf-8") as fh:
            readme = fh.read()
        self.assertIn("install-wl-tab.sh", readme)
        self.assertIn("Yar1klamer/3x-ui", readme)
        self.assertIn("Yar1klamer/wl-checker", readme)

    def test_install_wl_tab_script_syntax_and_help(self):
        script = os.path.join(REPO_ROOT, "scripts", "install-wl-tab.sh")
        self.assertTrue(os.access(script, os.X_OK))
        res = subprocess.run(["bash", "-n", script], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stderr)
        res = subprocess.run(["bash", script, "--help"], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("--rollback", res.stdout)
        self.assertIn("--sha256", res.stdout)

    def test_install_wl_tab_requires_sha_with_url(self):
        script = os.path.join(REPO_ROOT, "scripts", "install-wl-tab.sh")
        if not os.path.isfile("/usr/local/x-ui/x-ui"):
            self.skipTest("3x-ui is not installed on this host")
        res = subprocess.run(
            ["bash", script, "--url", "https://example.com/x-ui-wl"],
            capture_output=True, text=True,
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("--sha256", res.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
