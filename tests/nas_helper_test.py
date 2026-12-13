#!/usr/bin/env python3
import hashlib
import http.server
import json
import os
import shutil
import ssl
import stat
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "helpers"))
import nas_helper as nh  # noqa: E402


def _make_self_signed_cert(directory: str, cn: str = "127.0.0.1") -> tuple[str, str, str]:
    cert_path = os.path.join(directory, f"{cn}.crt")
    key_path = os.path.join(directory, f"{cn}.key")
    subprocess.run(
        [
            "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-keyout", key_path, "-out", cert_path, "-days", "30",
            "-subj", f"/CN={cn}",
            "-addext", "subjectAltName=IP:127.0.0.1",
        ],
        check=True,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    pem = Path(cert_path).read_text(encoding="utf-8")
    der = ssl.PEM_cert_to_DER_cert(pem)
    return cert_path, key_path, hashlib.sha256(der).hexdigest()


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
            self.send_header("Location", "https://127.0.0.1/other")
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
            self._send_json(200, {"hostname": "truenas-test", "version": "TrueNAS-SCALE-24.10.2", "uptime_seconds": 86400, "cores": 8, "loadavg": [1.6, 1.2, 0.9], "physmem": 64 * 1024**3})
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
        elif self.path == "/api/v2.0/pool/dataset/id/tank%2Fmedia":
            self._send_json(200, {
                "name": "tank/media",
                "mountpoint": {"parsed": "/mnt/tank/media"},
                "used": {"parsed": 350},
                "available": {"parsed": 150},
            })
        elif self.path.startswith("/api/v2.0/pool/dataset"):
            if self.__class__.mode == "dataset_too_big":
                self._send_json(500, {"error": "oversized"})
                return
            self._send_json(200, [{
                "name": "tank",
                "mountpoint": "/mnt/tank",
                "used": {"parsed": 400},
                "available": {"parsed": 600},
                "children": [
                    {"name": "tank/media", "mountpoint": "/mnt/tank/media", "used": {"parsed": 300}, "available": {"parsed": 200}},
                    {"name": "tank/zvol0", "type": "VOLUME", "mountpoint": "none", "used": {"parsed": 100}, "available": {"parsed": 100}},
                ],
            }])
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
        elif self.path in ("/api/v2.0/app/start", "/api/v2.0/app/stop", "/api/v2.0/app/redeploy"):
            self._send_json(200, {"ok": True})
        else:
            self._send_json(404, {})


def _start_https_server(handler_cls, cert_path: str, key_path: str):
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler_cls)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(certfile=cert_path, keyfile=key_path)
    srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
    th = threading.Thread(target=srv.serve_forever, daemon=True)
    th.start()
    return srv, srv.server_address[1]


class NasHelperTests(unittest.TestCase):
    def test_strict_https_only_url_policy(self):
        url, key = nh.normalize_base_url("truenas.local")
        self.assertEqual(url, "https://truenas.local")
        self.assertEqual(key, ("https", "truenas.local", 443))
        self.assertEqual(nh.normalize_base_url("https://10.243.232.9:8443")[0], "https://10.243.232.9:8443")

        # Plaintext HTTP is STRICTLY rejected everywhere (LAN, VPN, loopback, public)
        self.assertEqual(nh.normalize_base_url("http://10.243.232.9")[0], None)
        self.assertEqual(nh.normalize_base_url("http://100.64.1.2")[0], None)
        self.assertEqual(nh.normalize_base_url("http://truenas.local")[0], None)
        self.assertEqual(nh.normalize_base_url("http://127.0.0.1:8080")[0], None)
        self.assertEqual(nh.normalize_base_url("http://example.com")[0], None)
        self.assertEqual(nh.normalize_base_url("https://user:pass@truenas.local")[0], None)

    def test_private_config_0600_and_permissive_remediation(self):
        with tempfile.TemporaryDirectory() as td:
            cfg = os.path.join(td, "config.json")
            nh.write_private_config({"url": "https://truenas.local", "apiKey": "abc"}, cfg)
            self.assertEqual(stat.S_IMODE(os.stat(cfg).st_mode), 0o600)
            data, warn = nh.read_private_config(cfg)
            self.assertEqual(warn, "")
            self.assertEqual(data["apiKey"], "abc")

            os.chmod(cfg, 0o644)
            data2, warn2 = nh.read_private_config(cfg)
            self.assertEqual(warn2, "permissive_remediated")
            self.assertEqual(data2, {})
            self.assertEqual(stat.S_IMODE(os.stat(cfg).st_mode), 0o600)

            ok_del, err_del = nh.delete_private_config(cfg)
            self.assertTrue(ok_del)
            self.assertEqual(err_del, "")
            self.assertFalse(os.path.exists(cfg))

    @unittest.skipUnless(shutil.which("openssl"), "openssl required for local HTTPS test fixture")
    def test_https_tofu_pinning_origin_binding_and_deadlines(self):
        with tempfile.TemporaryDirectory() as td:
            cert_path, key_path, cert_sha = _make_self_signed_cert(td, "truenas")
            MockTrueNasHandler.received_auth = []
            MockTrueNasHandler.mode = "ok"
            srv, port = _start_https_server(MockTrueNasHandler, cert_path, key_path)

            spy_received: list[str] = []

            class SpyHandler(http.server.BaseHTTPRequestHandler):
                def log_message(self, fmt, *args):
                    pass

                def do_GET(self):
                    spy_received.append(self.headers.get("Authorization", ""))
                    self.send_response(200)
                    self.end_headers()

            spy_srv, spy_port = _start_https_server(SpyHandler, cert_path, key_path)

            try:
                cfg = os.path.join(td, "config.json")

                # 1. Self-signed HTTPS without pin MUST return tlsUntrusted WITHOUT transmitting Authorization!
                untrusted = nh.cmd_save_config(
                    {"url": f"https://127.0.0.1:{port}", "apiKey": "secret-nas-token"},
                    cfg_path=cfg,
                )
                self.assertFalse(untrusted["ok"])
                self.assertTrue(untrusted.get("tlsUntrusted"))
                self.assertEqual(untrusted["certInfo"]["sha256"], cert_sha)
                self.assertEqual(MockTrueNasHandler.received_auth, [])

                # 2. Wrong pin MUST fail BEFORE transmitting Authorization!
                wrong_pin = nh.cmd_save_config(
                    {"url": f"https://127.0.0.1:{port}", "apiKey": "secret-nas-token", "pinnedCertSha256": "0" * 64},
                    cfg_path=cfg,
                )
                self.assertFalse(wrong_pin["ok"])
                self.assertTrue(wrong_pin.get("tlsUntrusted"))
                self.assertEqual(MockTrueNasHandler.received_auth, [])

                # 3. Correct TOFU pin succeeds and fetches full TrueNAS snapshot
                res = nh.cmd_save_config(
                    {"url": f"https://127.0.0.1:{port}", "apiKey": "secret-nas-token", "pinnedCertSha256": cert_sha},
                    cfg_path=cfg,
                )
                self.assertTrue(res["ok"], res)
                self.assertEqual(res["server"]["hostname"], "truenas-test")
                self.assertEqual(res["server"]["cores"], 8)
                self.assertEqual(res["server"]["loadPct"], 20)
                self.assertEqual(res["pools"][0]["usedPct"], 40)

                # 3b. Guarded app action: read-only, bad name, missing/mismatched origin refused; matching origin works
                ro = nh.cmd_app_action("plex", "stop", expected_url=f"https://127.0.0.1:{port}", read_only=True, cfg_path=cfg)
                self.assertFalse(ro["ok"])
                bad = nh.cmd_app_action("../bad", "stop", expected_url=f"https://127.0.0.1:{port}", read_only=False, cfg_path=cfg)
                self.assertFalse(bad["ok"])
                missing_orig = nh.cmd_app_action("plex", "stop", expected_url="", read_only=False, cfg_path=cfg)
                self.assertFalse(missing_orig["ok"])
                wrong_orig = nh.cmd_app_action("plex", "stop", expected_url=f"https://127.0.0.1:{spy_port}", read_only=False, cfg_path=cfg)
                self.assertFalse(wrong_orig["ok"])
                self.assertTrue(wrong_orig.get("staleOrigin"))
                stale_snap = nh.cmd_snapshot(full=True, expected_url=f"https://127.0.0.1:{spy_port}", cfg_path=cfg)
                self.assertFalse(stale_snap["ok"])
                self.assertTrue(stale_snap.get("staleOrigin"))
                act = nh.cmd_app_action("plex", "stop", expected_url=f"https://127.0.0.1:{port}", read_only=False, cfg_path=cfg)
                self.assertTrue(act["ok"], act)
                self.assertEqual(act["actionApp"], "plex")

                # 3c. Bounded clipboard API key helper rejects oversized & stalled offers
                big_clip = nh.cmd_read_key_clipboard(argv_override=[sys.executable, "-c", "print('K' * 2000)"], timeout=1.5, max_bytes=512)
                self.assertFalse(big_clip["ok"])
                self.assertIn("size limit", big_clip["error"].lower())
                good_clip = nh.cmd_read_key_clipboard(argv_override=[sys.executable, "-c", "print('1-AbCdEfGhIjKlMnOpQrStUvWx')"], timeout=1.5, max_bytes=512)
                self.assertTrue(good_clip["ok"], good_clip)
                self.assertEqual(res["disks"][0]["tempC"], 38)
                self.assertEqual(res["apps"][0]["name"], "plex")
                self.assertEqual(len(res["shares"]), 2)
                # SMB share matches child dataset /mnt/tank/media (300/500 = 60%)
                self.assertEqual(res["shares"][0]["usedPct"], 60)
                self.assertEqual(res["shares"][0]["usedBytes"], 300)
                self.assertEqual(res["shares"][0]["totalBytes"], 500)
                # NFS subpath /mnt/tank/isos falls back to parent dataset /mnt/tank (400/1000 = 40%)
                self.assertEqual(res["shares"][1]["usedPct"], 40)
                self.assertEqual(res["summary"]["totalUsedBytes"], 400)
                self.assertEqual(res["summary"]["totalCapacityBytes"], 1000)
                self.assertEqual(res["summary"]["totalUsagePct"], 40)
                self.assertEqual(res["summary"]["alertCount"], 1)

                # 3d. Fallback per-share dataset lookup when full dataset tree is unavailable
                MockTrueNasHandler.mode = "dataset_too_big"
                fb_snap = nh.cmd_snapshot(full=True, cfg_path=cfg)
                self.assertTrue(fb_snap["ok"], fb_snap)
                # /mnt/tank/media resolved via /api/v2.0/pool/dataset/id/tank%2Fmedia (350/500 = 70%)
                self.assertEqual(fb_snap["shares"][0]["usedPct"], 70)
                # /mnt/tank/isos falls back to pool root /mnt/tank from /api/v2.0/pool (400/1000 = 40%)
                self.assertEqual(fb_snap["shares"][1]["usedPct"], 40)
                self.assertEqual(fb_snap["summary"]["totalUsagePct"], 40)
                MockTrueNasHandler.mode = "ok"

                # 4. Same origin with blank API key reuses saved key & pin
                res_same = nh.cmd_save_config({"url": f"https://127.0.0.1:{port}", "apiKey": ""}, cfg_path=cfg)
                self.assertTrue(res_same["ok"])

                # 5. DIFFERENT origin (spy port) with blank API key MUST fail locally & NEVER hit spy server!
                res_diff = nh.cmd_save_config({"url": f"https://127.0.0.1:{spy_port}", "apiKey": ""}, cfg_path=cfg)
                self.assertFalse(res_diff["ok"])
                self.assertEqual(spy_received, [])

                # 6. Redirects rejected & trickle response aborted within wall-clock deadline
                MockTrueNasHandler.mode = "redirect"
                with self.assertRaises(nh.NasRequestError) as cm:
                    nh._http_json_request(f"https://127.0.0.1:{port}", "/api/v2.0/system/info", "tok", pinned_sha256=cert_sha, timeout_sec=1.5)
                self.assertIn("Redirect", str(cm.exception))

                MockTrueNasHandler.mode = "trickle"
                t0 = time.monotonic()
                with self.assertRaises(nh.NasRequestError) as cm2:
                    nh._http_json_request(f"https://127.0.0.1:{port}", "/api/v2.0/system/info", "tok", pinned_sha256=cert_sha, timeout_sec=0.5)
                elapsed = time.monotonic() - t0
                self.assertIn("timed out", str(cm2.exception).lower())
                self.assertLess(elapsed, 1.4)
            finally:
                MockTrueNasHandler.mode = "ok"
                srv.shutdown()
                srv.server_close()
                spy_srv.shutdown()
                spy_srv.server_close()


if __name__ == "__main__":
    unittest.main()
