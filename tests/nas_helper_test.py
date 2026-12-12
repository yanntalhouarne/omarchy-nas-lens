#!/usr/bin/env python3
import http.server
import json
import os
import stat
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "helpers"))
import nas_helper as nh  # noqa: E402


class MockTrueNasHandler(http.server.BaseHTTPRequestHandler):
    expected_token = "secret-nas-token"
    received_auth: list[str] = []
    mode = "ok"

    def log_message(self, fmt, *args):
        pass

    def _send_json(self, code: int, obj):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        auth = self.headers.get("Authorization", "")
        self.__class__.received_auth.append(auth)
        if self.__class__.mode == "redirect":
            self.send_response(302)
            self.send_header("Location", "http://127.0.0.1/other")
            self.end_headers()
            return
        if self.__class__.mode == "trickle":
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            try:
                for _ in range(30):
                    self.wfile.write(b" ")
                    self.wfile.flush()
                    time.sleep(0.15)
            except OSError:
                pass
            return
        if auth != f"Bearer {self.__class__.expected_token}":
            self._send_json(401, {"error": "unauthorized"})
            return

        if self.path == "/api/v2.0/system/info":
            self._send_json(200, {"hostname": "truenas-test", "version": "TrueNAS-SCALE-24.10.2", "uptime_seconds": 86400})
        elif self.path == "/api/v2.0/pool":
            self._send_json(200, [{
                "name": "tank",
                "status": "ONLINE",
                "healthy": True,
                "size": 1000,
                "allocated": 400,
                "free": 600,
                "scan": {"state": "FINISHED"},
                "topology": {"data": [{"type": "RAIDZ1", "children": [{"type": "DISK", "disk": "sda"}, {"type": "DISK", "disk": "sdb"}]}]},
            }])
        elif self.path.startswith("/api/v2.0/pool/dataset"):
            self._send_json(200, [{"name": "tank", "used": {"parsed": 400}, "available": {"parsed": 600}}])
        elif self.path == "/api/v2.0/disk":
            self._send_json(200, [{"name": "sda", "model": "IronWolf", "size": 4000000000000, "pool": "tank", "type": "HDD"}])
        elif self.path == "/api/v2.0/app":
            self._send_json(200, [{"name": "plex", "state": "RUNNING", "human_version": "1.41.0", "upgrade_available": False, "portals": {"Web UI": "https://truenas.local:32400"}}])
        elif self.path == "/api/v2.0/sharing/smb":
            self._send_json(200, [{"name": "Media", "path": "/mnt/tank/media", "enabled": True}])
        elif self.path == "/api/v2.0/sharing/nfs":
            self._send_json(200, [{"path": "/mnt/tank/isos", "enabled": True}])
        elif self.path == "/api/v2.0/alert/list":
            self._send_json(200, [{"level": "WARNING", "formatted": "Scrub due soon", "dismissed": False, "datetime": {"$date": 1797050000000}}])
        elif self.path.startswith("/api/v2.0/zfs/snapshot"):
            self._send_json(200, [{"id": "tank/media@auto-1", "dataset": "tank/media", "snapshot_name": "auto-1", "properties": {"used": {"parsed": 1048576}, "creation": {"parsed": 1797051000}}}])
        else:
            self._send_json(404, {"error": "not found"})

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or "0")
        if length > 0:
            self.rfile.read(length)
        if self.path == "/api/v2.0/disk/temperatures":
            self._send_json(200, {"sda": 38})
        else:
            self._send_json(404, {})


class NasHelperTests(unittest.TestCase):
    def test_url_normalization_and_https_policy(self):
        url, key = nh.normalize_base_url("truenas.local")
        self.assertEqual(url, "https://truenas.local")
        self.assertEqual(key, ("https", "truenas.local", 443))

        # Plaintext HTTP allowed on RFC1918 / loopback / .local / CGNAT
        self.assertEqual(nh.normalize_base_url("http://10.243.232.9:8080")[0], "http://10.243.232.9:8080")
        self.assertEqual(nh.normalize_base_url("http://100.64.1.2")[0], "http://100.64.1.2")
        self.assertEqual(nh.normalize_base_url("http://truenas.local")[0], "http://truenas.local")

        # Plaintext HTTP REJECTED on public hosts, embedded creds rejected
        self.assertEqual(nh.normalize_base_url("http://example.com")[0], None)
        self.assertEqual(nh.normalize_base_url("https://user:pass@truenas.local")[0], None)
        self.assertEqual(nh.normalize_base_url("ftp://truenas.local")[0], None)

    def test_private_config_0600_and_permissive_remediation(self):
        with tempfile.TemporaryDirectory() as td:
            cfg = os.path.join(td, "config.json")
            nh.write_private_config({"url": "https://truenas.local", "apiKey": "abc"}, cfg)
            mode = stat.S_IMODE(os.stat(cfg).st_mode)
            self.assertEqual(mode, 0o600)
            data, warn = nh.read_private_config(cfg)
            self.assertEqual(warn, "")
            self.assertEqual(data["apiKey"], "abc")

            # Simulate permissive 0644 file -> must auto-chmod to 0600 AND refuse reuse
            os.chmod(cfg, 0o644)
            data2, warn2 = nh.read_private_config(cfg)
            self.assertEqual(warn2, "permissive_remediated")
            self.assertEqual(data2, {})
            self.assertEqual(stat.S_IMODE(os.stat(cfg).st_mode), 0o600)

    def test_mock_truenas_snapshot_and_origin_bound_credentials(self):
        MockTrueNasHandler.received_auth = []
        MockTrueNasHandler.mode = "ok"
        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), MockTrueNasHandler)
        port = srv.server_address[1]
        th = threading.Thread(target=srv.serve_forever, daemon=True)
        th.start()

        # Spy server on a DIFFERENT port to prove origin change NEVER leaks saved token!
        spy_received: list[str] = []

        class SpyHandler(http.server.BaseHTTPRequestHandler):
            def log_message(self, fmt, *args):
                pass

            def do_GET(self):
                spy_received.append(self.headers.get("Authorization", ""))
                self.send_response(200)
                self.end_headers()

        spy_srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), SpyHandler)
        spy_port = spy_srv.server_address[1]
        spy_th = threading.Thread(target=spy_srv.serve_forever, daemon=True)
        spy_th.start()

        try:
            with tempfile.TemporaryDirectory() as td:
                cfg = os.path.join(td, "config.json")
                # 1. Save config & fetch full snapshot
                res = nh.cmd_save_config(
                    {"url": f"http://127.0.0.1:{port}", "apiKey": "secret-nas-token"},
                    cfg_path=cfg,
                )
                self.assertTrue(res["ok"], res)
                self.assertEqual(res["server"]["hostname"], "truenas-test")
                self.assertEqual(res["summary"]["totalPools"], 1)
                self.assertEqual(res["pools"][0]["usedPct"], 40)
                self.assertEqual(res["pools"][0]["diskCount"], 2)
                self.assertEqual(res["disks"][0]["tempC"], 38)
                self.assertEqual(res["apps"][0]["name"], "plex")
                self.assertEqual(len(res["shares"]), 2)
                self.assertEqual(res["summary"]["alertCount"], 1)
                self.assertEqual(len(res["snapshots"]), 1)

                # 2. Same origin with blank API key reuses saved key
                res_same = nh.cmd_save_config({"url": f"http://127.0.0.1:{port}", "apiKey": ""}, cfg_path=cfg)
                self.assertTrue(res_same["ok"])

                # 3. DIFFERENT origin (spy port) with blank API key MUST fail locally and NEVER hit spy server!
                res_diff = nh.cmd_save_config({"url": f"http://127.0.0.1:{spy_port}", "apiKey": ""}, cfg_path=cfg)
                self.assertFalse(res_diff["ok"])
                self.assertEqual(spy_received, [])
        finally:
            srv.shutdown()
            srv.server_close()
            spy_srv.shutdown()
            spy_srv.server_close()

    def test_no_redirect_and_wall_clock_trickle_deadline(self):
        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), MockTrueNasHandler)
        port = srv.server_address[1]
        th = threading.Thread(target=srv.serve_forever, daemon=True)
        th.start()
        try:
            MockTrueNasHandler.mode = "redirect"
            with self.assertRaises(nh.NasRequestError) as cm:
                nh._http_json_request(f"http://127.0.0.1:{port}", "/api/v2.0/system/info", "tok", timeout_sec=1.5)
            self.assertIn("Redirect", str(cm.exception))

            MockTrueNasHandler.mode = "trickle"
            t0 = time.monotonic()
            with self.assertRaises(nh.NasRequestError) as cm2:
                nh._http_json_request(f"http://127.0.0.1:{port}", "/api/v2.0/system/info", "tok", timeout_sec=0.5)
            elapsed = time.monotonic() - t0
            self.assertIn("timed out", str(cm2.exception).lower())
            self.assertLess(elapsed, 1.3)
        finally:
            MockTrueNasHandler.mode = "ok"
            srv.shutdown()
            srv.server_close()


if __name__ == "__main__":
    unittest.main()
