#!/usr/bin/env python3
"""
NasLens helper for Omarchy.

Pure Python 3 stdlib only. Read-only TrueNAS SCALE / CORE REST API v2.0 client
with:
  - Strict private 0600 config storage (O_NOFOLLOW | O_NONBLOCK, fstat UID/mode
    checks, atomic mkstemp + fsync + os.replace)
  - Origin-bound API key reuse (scheme + host + port)
  - No-redirect http.client transport with monotonic wall-clock deadline on
    connect, handshake, headers, and read1() chunks
  - Strict HTTPS for public hosts (private LAN / VPN / .local HTTP guard)
  - Pre-request TOFU SHA-256 TLS certificate pinning (verifies peer cert BEFORE
    sending Authorization header)
"""

from __future__ import annotations

import argparse
import hashlib
import hmac
import http.client
import ipaddress
import json
import os
import re
import selectors
import shutil
import socket
import ssl
import stat
import subprocess
import sys
import tempfile
import time
import urllib.parse
from typing import Any

MAX_CONFIG_BYTES = 64 * 1024
MAX_BODY_BYTES = 512 * 1024
MAX_SUBPROC_BYTES = 128 * 1024
DEFAULT_TIMEOUT_SEC = 5.0
HOST_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9.-]{0,252}$")
SHA256_HEX_RE = re.compile(r"^[0-9a-f]{64}$")
APP_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
SAFE_DATASET_ID_RE = re.compile(r"^[A-Za-z0-9._-]+(?:/[A-Za-z0-9._ -]+){1,6}$")
API_KEY_CLIP_RE = re.compile(r"^[A-Za-z0-9._~:/+=-]{12,512}$")
SAFE_HTTP_URL_RE = re.compile(r"^https?://[A-Za-z0-9.\[\]:-]{1,180}(?:/[A-Za-z0-9._~:/?#\[\]@!$&'()*+,;=-]{0,200})?$")
CGNAT_NET = ipaddress.ip_network("100.64.0.0/10")


def clean_text(raw: Any, max_len: int = 140) -> str:
    s = re.sub(r"[\x00-\x1f\x7f]+", " ", str("" if raw is None else raw)).strip()
    if len(s) > max_len:
        return s[: max(1, max_len - 1)] + "…"
    return s


def config_dir_path() -> str:
    base = os.environ.get("XDG_CONFIG_HOME") or os.path.join(os.path.expanduser("~"), ".config")
    return os.path.join(base, "omarchy", "nas-lens")


def config_file_path() -> str:
    return os.path.join(config_dir_path(), "config.json")


def is_private_or_local_host(host: str) -> bool:
    h = (host or "").strip().lower().rstrip(".")
    if not h:
        return False
    if h in ("localhost", "localhost.localdomain"):
        return True
    if h.endswith(".local") or h.endswith(".lan") or h.endswith(".home.arpa") or h.endswith(".internal"):
        return True
    try:
        ip = ipaddress.ip_address(h)
        if ip.is_private or ip.is_loopback or ip.is_link_local:
            return True
        if isinstance(ip, ipaddress.IPv4Address) and ip in CGNAT_NET:
            return True
        return False
    except ValueError:
        return False


def normalize_base_url(raw: str) -> tuple[str, tuple[str, str, int]] | tuple[None, None]:
    """Normalize TrueNAS base URL. Strictly requires https:// so bearer keys never traverse plaintext HTTP."""
    s = (raw or "").strip()
    if not s or any(c in s for c in ("\r", "\n", "\x00", " ")):
        return None, None
    if "://" not in s:
        s = "https://" + s
    try:
        u = urllib.parse.urlparse(s)
    except ValueError:
        return None, None
    scheme = (u.scheme or "").lower()
    if scheme != "https":
        return None, None
    if u.username is not None or u.password is not None:
        return None, None
    host = (u.hostname or "").strip().lower()
    if not host:
        return None, None
    is_ip = False
    try:
        ipaddress.ip_address(host)
        is_ip = True
    except ValueError:
        if not HOST_RE.match(host) or host.startswith("-"):
            return None, None
    try:
        port = u.port or 443
    except ValueError:
        return None, None
    if port < 1 or port > 65535:
        return None, None
    netloc_host = f"[{host}]" if (is_ip and ":" in host) else host
    netloc = netloc_host if port == 443 else f"{netloc_host}:{port}"
    return f"https://{netloc}", ("https", host, int(port))


def origin_key(raw_url: str) -> tuple[str, str, int] | None:
    _, key = normalize_base_url(raw_url)
    return key


def normalize_sha256(raw: str) -> str:
    cleaned = re.sub(r"[^0-9a-fA-F]", "", str(raw or "")).lower()
    return cleaned if SHA256_HEX_RE.match(cleaned) else ""


def format_fingerprint(hex64: str) -> str:
    h = normalize_sha256(hex64)
    if not h:
        return ""
    return ":".join(h[i : i + 2].upper() for i in range(0, len(h), 2))


def read_private_config(path: str | None = None) -> tuple[dict[str, Any], str]:
    """Read 0600 config safely. Returns (config_dict, warning_code)."""
    cfg_path = path or config_file_path()
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(cfg_path, flags)
    except FileNotFoundError:
        return {}, ""
    except OSError:
        return {}, "unreadable"

    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            return {}, "not_regular"
        if st.st_uid != os.getuid():
            return {}, "wrong_owner"
        if st.st_mode & 0o077:
            try:
                os.fchmod(fd, 0o600)
            except OSError:
                pass
            return {}, "permissive_remediated"
        chunks: list[bytes] = []
        total = 0
        while True:
            part = os.read(fd, 8192)
            if not part:
                break
            total += len(part)
            if total > MAX_CONFIG_BYTES:
                return {}, "too_large"
            chunks.append(part)
        data = json.loads(b"".join(chunks).decode("utf-8"))
        if not isinstance(data, dict):
            return {}, "invalid_json"
        return data, ""
    except (OSError, ValueError):
        return {}, "invalid_json"
    finally:
        try:
            os.close(fd)
        except OSError:
            pass


def write_private_config(data: dict[str, Any], path: str | None = None) -> None:
    cfg_path = path or config_file_path()
    cfg_dir = os.path.dirname(cfg_path)
    os.makedirs(cfg_dir, mode=0o700, exist_ok=True)
    try:
        os.chmod(cfg_dir, 0o700)
    except OSError:
        pass
    payload = (json.dumps(data, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
    fd, tmp_path = tempfile.mkstemp(dir=cfg_dir, prefix=".nas-", suffix=".tmp")
    try:
        os.fchmod(fd, 0o600)
        view = memoryview(payload)
        written = 0
        while written < len(view):
            written += os.write(fd, view[written:])
        os.fsync(fd)
        os.close(fd)
        fd = -1
        os.replace(tmp_path, cfg_path)
    except Exception:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise


def delete_private_config(path: str | None = None) -> tuple[bool, str]:
    cfg_path = path or config_file_path()
    try:
        os.unlink(cfg_path)
        return True, ""
    except FileNotFoundError:
        return True, ""
    except OSError as exc:
        return False, clean_text(str(exc), 120)


class NasTlsUntrustedError(Exception):
    def __init__(self, cert_info: dict[str, Any], message: str) -> None:
        super().__init__(message)
        self.cert_info = cert_info


class NasRequestError(Exception):
    pass


def _inspect_peer_certificate(host: str, port: int, timeout: float = 3.5) -> dict[str, Any]:
    """Fetch leaf DER certificate purely to display its SHA-256 fingerprint for TOFU pinning."""
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    sni = None
    try:
        ipaddress.ip_address(host)
    except ValueError:
        sni = host
    with socket.create_connection((host, port), timeout=max(0.5, timeout)) as raw_sock:
        raw_sock.settimeout(max(0.5, timeout))
        with ctx.wrap_socket(raw_sock, server_hostname=sni) as tls_sock:
            der = tls_sock.getpeercert(binary_form=True)
    if not der:
        raise NasRequestError("Server did not present a TLS certificate.")
    sha256_hex = hashlib.sha256(der).hexdigest()
    return {
        "host": host,
        "port": port,
        "sha256": sha256_hex,
        "fingerprint": format_fingerprint(sha256_hex),
    }


def _http_json_request(
    base_url: str,
    endpoint: str,
    api_key: str,
    method: str = "GET",
    body_obj: Any = None,
    pinned_sha256: str = "",
    timeout_sec: float = DEFAULT_TIMEOUT_SEC,
    max_bytes: int = MAX_BODY_BYTES,
) -> tuple[int, Any]:
    norm_url, okey = normalize_base_url(base_url)
    if not norm_url or not okey:
        raise NasRequestError("Invalid TrueNAS URL (HTTPS is strictly required).")
    _, host, port = okey
    pin = normalize_sha256(pinned_sha256)
    deadline = time.monotonic() + max(0.4, float(timeout_sec))

    def rem_time() -> float:
        r = deadline - time.monotonic()
        if r <= 0:
            raise NasRequestError("TrueNAS request timed out.")
        return r

    body_bytes: bytes | None = None
    headers = {
        "Authorization": f"Bearer {api_key}",
        "Accept": "application/json",
        "User-Agent": "NasLens/1.0",
        "Connection": "close",
    }
    if body_obj is not None:
        body_bytes = json.dumps(body_obj).encode("utf-8")
        headers["Content-Type"] = "application/json"

    if pin:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
    else:
        ctx = ssl.create_default_context()
    conn = http.client.HTTPSConnection(host, port, timeout=rem_time(), context=ctx)

    try:
        try:
            conn.connect()
        except ssl.SSLCertVerificationError as exc:
            if not pin:
                cert_info = _inspect_peer_certificate(host, port, timeout=min(3.0, max(0.5, deadline - time.monotonic())))
                raise NasTlsUntrustedError(cert_info, clean_text(str(exc), 140)) from exc
            raise NasRequestError(f"TLS verification failed: {clean_text(str(exc), 120)}") from exc
        except (ssl.SSLError, socket.timeout, TimeoutError, OSError) as exc:
            raise NasRequestError(f"Connection failed: {clean_text(str(exc), 120)}") from exc

        # Verify pinned certificate BEFORE sending Authorization header!
        if pin:
            sock = conn.sock
            if not isinstance(sock, ssl.SSLSocket):
                raise NasRequestError("TLS socket unavailable for pin verification.")
            der = sock.getpeercert(binary_form=True)
            if not der:
                raise NasRequestError("Peer did not present a TLS certificate.")
            actual = hashlib.sha256(der).hexdigest()
            if not hmac.compare_digest(actual, pin):
                cert_info = {
                    "host": host,
                    "port": port,
                    "sha256": actual,
                    "fingerprint": format_fingerprint(actual),
                    "mismatch": True,
                }
                raise NasTlsUntrustedError(cert_info, "Pinned TLS certificate fingerprint mismatch.")

        if conn.sock is not None:
            conn.sock.settimeout(rem_time())
        conn.request(method, endpoint, body=body_bytes, headers=headers)
        if conn.sock is not None:
            conn.sock.settimeout(rem_time())
        resp = conn.getresponse()

        if 300 <= resp.status < 400:
            raise NasRequestError(f"Redirects are disabled (HTTP {resp.status}). Use the final TrueNAS URL directly.")

        chunks: list[bytes] = []
        total = 0
        while True:
            left = rem_time()
            if conn.sock is not None:
                conn.sock.settimeout(left)
            want = min(16384, max_bytes - total + 1)
            part = resp.read1(want) if hasattr(resp, "read1") else resp.read(want)
            if not part:
                break
            total += len(part)
            if total > max_bytes:
                raise NasRequestError("TrueNAS response exceeded safety size limit.")
            chunks.append(part)

        raw_body = b"".join(chunks).decode("utf-8", errors="replace")
        if resp.status == 401 or resp.status == 403:
            raise NasRequestError(f"Authentication failed (HTTP {resp.status}). Check your TrueNAS API key.")
        if resp.status >= 400:
            return resp.status, None
        if not raw_body.strip():
            return resp.status, None
        try:
            return resp.status, json.loads(raw_body)
        except ValueError as exc:
            raise NasRequestError("TrueNAS returned invalid JSON.") from exc
    except (socket.timeout, TimeoutError) as exc:
        raise NasRequestError("TrueNAS request timed out.") from exc
    except http.client.HTTPException as exc:
        raise NasRequestError(f"HTTP error: {clean_text(str(exc), 120)}") from exc
    finally:
        try:
            conn.close()
        except OSError:
            pass


def _count_topology_disks(topology: Any) -> int:
    if not isinstance(topology, dict):
        return 0
    count = 0

    def walk(node: Any) -> None:
        nonlocal count
        if isinstance(node, list):
            for item in node:
                walk(item)
        elif isinstance(node, dict):
            children = node.get("children")
            if isinstance(children, list) and children:
                walk(children)
            elif node.get("type") == "DISK" or node.get("disk"):
                count += 1

    for section in topology.values():
        walk(section)
    return count


def _parse_int(val: Any) -> int:
    if isinstance(val, dict):
        val = val.get("parsed", val.get("rawvalue", 0))
    try:
        return int(float(val))
    except (TypeError, ValueError):
        return 0


def _sanitize_portal_url(raw: Any) -> str:
    s = str(raw or "").strip()
    if not s or not SAFE_HTTP_URL_RE.match(s):
        return ""
    norm, _ = normalize_base_url(s)
    if not norm:
        return ""
    try:
        u = urllib.parse.urlparse(s)
        path = u.path or ""
        if ".." in path:
            return ""
        return norm + path
    except ValueError:
        return ""


def _parse_str(val: Any) -> str:
    if isinstance(val, dict):
        val = val.get("parsed", val.get("value", val.get("rawvalue", "")))
    return str(val or "").strip()


def _flatten_datasets(datasets_raw: Any) -> tuple[dict[str, dict[str, Any]], dict[str, dict[str, int]]]:
    """Recursively flatten TrueNAS /api/v2.0/pool/dataset trees by dataset name and mountpoint."""
    root_by_name: dict[str, dict[str, Any]] = {}
    by_mount: dict[str, dict[str, int]] = {}
    visited = 0

    def walk(nodes: Any, depth: int) -> None:
        nonlocal visited
        if not isinstance(nodes, list) or depth > 8 or visited >= 512:
            return
        for ds in nodes:
            if visited >= 512:
                break
            if not isinstance(ds, dict):
                continue
            visited += 1
            name = str(ds.get("name") or "").strip().strip("/")
            if name and "/" not in name:
                root_by_name[name] = ds
            ds_type = str(ds.get("type") or "").upper()
            used = max(0, _parse_int(ds.get("used")))
            avail = max(0, _parse_int(ds.get("available")))
            total = used + avail
            if total > 0 and ds_type != "VOLUME":
                pct = max(0, min(100, int(round((used * 100.0) / total))))
                raw_mp = _parse_str(ds.get("mountpoint"))
                if raw_mp.startswith("/"):
                    mp = raw_mp.rstrip("/")
                elif raw_mp.lower() in ("none", "legacy", "-"):
                    mp = ""
                else:
                    mp = f"/mnt/{name}" if name else ""
                if mp:
                    by_mount[mp] = {"usedBytes": used, "totalBytes": total, "usedPct": pct}
            children = ds.get("children")
            if isinstance(children, list) and children:
                walk(children, depth + 1)

    walk(datasets_raw, 0)
    return root_by_name, by_mount


def _lookup_share_usage(raw_path: Any, by_mount: dict[str, dict[str, int]]) -> tuple[int, int, int]:
    """Find the deepest matching ZFS dataset mountpoint for an SMB/NFS share path."""
    p = str(raw_path or "").strip().rstrip("/")
    if not p or not p.startswith("/"):
        return 0, 0, -1
    cur = p
    for _ in range(16):
        hit = by_mount.get(cur)
        if hit is not None:
            return hit["usedBytes"], hit["totalBytes"], hit["usedPct"]
        slash = cur.rfind("/")
        if slash <= 0:
            break
        cur = cur[:slash]
    return 0, 0, -1


def normalize_snapshot(
    base_url: str,
    sys_info: Any,
    pools_raw: Any,
    datasets_raw: Any,
    disks_raw: Any,
    temps_raw: Any,
    apps_raw: Any,
    smb_raw: Any,
    nfs_raw: Any,
    alerts_raw: Any,
    snaps_raw: Any,
) -> dict[str, Any]:
    sinfo = sys_info if isinstance(sys_info, dict) else {}
    hostname = clean_text(sinfo.get("hostname") or urllib.parse.urlparse(base_url).hostname or "TrueNAS", 48)
    version = clean_text(sinfo.get("version") or "", 48)
    uptime_sec = max(0, _parse_int(sinfo.get("uptime_seconds")))
    cores = max(0, _parse_int(sinfo.get("cores")))
    physmem = max(0, _parse_int(sinfo.get("physmem")))
    loadavg = sinfo.get("loadavg")
    load1m = 0.0
    if isinstance(loadavg, list) and loadavg:
        try:
            load1m = max(0.0, round(float(loadavg[0]), 2))
        except (TypeError, ValueError):
            load1m = 0.0
    load_pct = min(100, int(round((load1m / cores) * 100.0))) if cores > 0 else 0

    # Map root dataset & all child datasets (mountpoints) for pool & per-share storage usage
    ds_by_name, ds_by_mount = _flatten_datasets(datasets_raw)

    pools: list[dict[str, Any]] = []
    if isinstance(pools_raw, list):
        for p in pools_raw[:16]:
            if not isinstance(p, dict):
                continue
            pname = clean_text(p.get("name") or "pool", 48)
            status = clean_text(p.get("status") or ("ONLINE" if p.get("healthy") else "UNKNOWN"), 24).upper()
            healthy = bool(p.get("healthy")) if "healthy" in p else (status == "ONLINE")
            ds = ds_by_name.get(pname, {})
            used = _parse_int(ds.get("used")) or _parse_int(p.get("allocated"))
            avail = _parse_int(ds.get("available")) or _parse_int(p.get("free"))
            total = (used + avail) if (used + avail) > 0 else _parse_int(p.get("size"))
            pct = int(round((used * 100.0) / total)) if total > 0 else 0
            pct = max(0, min(100, pct))
            scan = p.get("scan") if isinstance(p.get("scan"), dict) else {}
            scrub_state = clean_text(scan.get("state") or "NONE", 24)
            pools.append({
                "name": pname,
                "status": status,
                "healthy": healthy,
                "usedBytes": used,
                "freeBytes": max(0, total - used),
                "totalBytes": total,
                "usedPct": pct,
                "diskCount": _count_topology_disks(p.get("topology")),
                "scrubState": scrub_state,
            })
            if total > 0 and f"/mnt/{pname}" not in ds_by_mount:
                ds_by_mount[f"/mnt/{pname}"] = {"usedBytes": used, "totalBytes": total, "usedPct": pct}

    temp_map = temps_raw if isinstance(temps_raw, dict) else {}
    disks: list[dict[str, Any]] = []
    if isinstance(disks_raw, list):
        for d in disks_raw[:24]:
            if not isinstance(d, dict):
                continue
            dname = clean_text(d.get("name") or "", 24)
            if not dname:
                continue
            tval = temp_map.get(dname)
            temp_c = int(round(float(tval))) if isinstance(tval, (int, float)) else -1
            disks.append({
                "name": dname,
                "model": clean_text(d.get("model") or d.get("type") or "", 36),
                "sizeBytes": max(0, _parse_int(d.get("size"))),
                "pool": clean_text(d.get("pool") or "", 32),
                "type": clean_text(d.get("type") or "", 12).upper(),
                "tempC": temp_c,
            })
    disks.sort(key=lambda x: (-(x["tempC"] if x["tempC"] >= 0 else -1), x["name"]))

    apps: list[dict[str, Any]] = []
    if isinstance(apps_raw, list):
        for a in apps_raw[:24]:
            if not isinstance(a, dict):
                continue
            aname = clean_text(a.get("name") or a.get("id") or "", 40)
            if not aname:
                continue
            state = clean_text(a.get("state") or a.get("status") or "UNKNOWN", 20).upper()
            ver = clean_text(a.get("human_version") or a.get("version") or "", 24)
            portal = ""
            portals = a.get("portals")
            if isinstance(portals, dict):
                for pv in portals.values():
                    cand = pv[0] if isinstance(pv, list) and pv else pv
                    portal = _sanitize_portal_url(cand)
                    if portal:
                        break
            apps.append({
                "name": aname,
                "state": state,
                "version": ver,
                "upgradeAvailable": bool(a.get("upgrade_available") or a.get("update_available")),
                "portalUrl": portal,
            })
    apps.sort(key=lambda x: (0 if x["state"] in ("RUNNING", "ACTIVE") else 1, x["name"].lower()))

    shares: list[dict[str, Any]] = []
    if isinstance(smb_raw, list):
        for sh in smb_raw[:20]:
            if isinstance(sh, dict):
                sp = str(sh.get("path") or "")
                su, stot, spct = _lookup_share_usage(sp, ds_by_mount)
                shares.append({
                    "protocol": "SMB",
                    "name": clean_text(sh.get("name") or sp or "share", 36),
                    "path": clean_text(sp, 72),
                    "enabled": bool(sh.get("enabled", True)),
                    "usedBytes": su,
                    "totalBytes": stot,
                    "usedPct": spct,
                })
    if isinstance(nfs_raw, list):
        for sh in nfs_raw[:20]:
            if isinstance(sh, dict):
                p = sh.get("path") or (sh.get("paths")[0] if isinstance(sh.get("paths"), list) and sh.get("paths") else "")
                su, stot, spct = _lookup_share_usage(p, ds_by_mount)
                shares.append({
                    "protocol": "NFS",
                    "name": clean_text(os.path.basename(str(p).rstrip("/")) or str(p) or "export", 36),
                    "path": clean_text(p, 72),
                    "enabled": bool(sh.get("enabled", True)),
                    "usedBytes": su,
                    "totalBytes": stot,
                    "usedPct": spct,
                })

    alerts: list[dict[str, Any]] = []
    if isinstance(alerts_raw, list):
        for al in alerts_raw:
            if not isinstance(al, dict) or al.get("dismissed"):
                continue
            level = clean_text(al.get("level") or "INFO", 16).upper()
            msg = clean_text(al.get("formatted") or al.get("text") or al.get("klass") or "", 140)
            dt = al.get("datetime")
            epoch = 0
            if isinstance(dt, dict) and isinstance(dt.get("$date"), (int, float)):
                epoch = int(dt["$date"] // 1000)
            alerts.append({"level": level, "message": msg, "epoch": epoch})
    sev_order = {"CRITICAL": 0, "ALERT": 0, "EMERGENCY": 0, "ERROR": 1, "WARNING": 2, "NOTICE": 3, "INFO": 4}
    alerts.sort(key=lambda x: (sev_order.get(x["level"], 5), -(x["epoch"])))

    snapshots: list[dict[str, Any]] = []
    if isinstance(snaps_raw, list):
        for sn in snaps_raw[:16]:
            if not isinstance(sn, dict):
                continue
            props = sn.get("properties") if isinstance(sn.get("properties"), dict) else {}
            created = _parse_int(props.get("creation"))
            used = _parse_int(props.get("used"))
            snapshots.append({
                "id": clean_text(sn.get("id") or sn.get("name") or "", 72),
                "dataset": clean_text(sn.get("dataset") or "", 44),
                "name": clean_text(sn.get("snapshot_name") or "", 44),
                "usedBytes": max(0, used),
                "epoch": max(0, created),
            })
    snapshots.sort(key=lambda x: -(x["epoch"]))

    degraded_pools = sum(1 for p in pools if not p["healthy"] or p["status"] != "ONLINE")
    crit_alerts = sum(1 for a in alerts if a["level"] in ("CRITICAL", "ALERT", "EMERGENCY", "ERROR"))
    warn_alerts = sum(1 for a in alerts if a["level"] == "WARNING")
    max_usage_pct = max((p["usedPct"] for p in pools), default=0)
    total_used_bytes = sum(p["usedBytes"] for p in pools)
    total_capacity_bytes = sum(p["totalBytes"] for p in pools)
    total_usage_pct = max(0, min(100, int(round((total_used_bytes * 100.0) / total_capacity_bytes)))) if total_capacity_bytes > 0 else 0
    max_temp_c = max((d["tempC"] for d in disks if d["tempC"] >= 0), default=-1)
    running_apps = sum(1 for a in apps if a["state"] in ("RUNNING", "ACTIVE"))

    return {
        "ok": True,
        "configured": True,
        "nowEpochSec": int(time.time()),
        "server": {
            "url": base_url,
            "hostname": hostname,
            "version": version,
            "uptimeSec": uptime_sec,
            "cores": cores,
            "load1m": load1m,
            "loadPct": load_pct,
            "physMemBytes": physmem,
        },
        "pools": pools,
        "disks": disks,
        "apps": apps,
        "shares": shares,
        "alerts": alerts[:16],
        "snapshots": snapshots[:12],
        "summary": {
            "totalPools": len(pools),
            "degradedPools": degraded_pools,
            "maxUsagePct": max_usage_pct,
            "totalUsedBytes": total_used_bytes,
            "totalCapacityBytes": total_capacity_bytes,
            "totalUsagePct": total_usage_pct,
            "maxTempC": max_temp_c,
            "runningApps": running_apps,
            "totalApps": len(apps),
            "totalShares": len(shares),
            "alertCount": len(alerts),
            "criticalAlerts": crit_alerts,
            "warningAlerts": warn_alerts,
        },
    }


def _fetch_truenas_snapshot(base_url: str, api_key: str, pinned_sha256: str, full: bool) -> dict[str, Any]:
    _, sys_info = _http_json_request(base_url, "/api/v2.0/system/info", api_key, pinned_sha256=pinned_sha256)
    _, pools_raw = _http_json_request(base_url, "/api/v2.0/pool", api_key, pinned_sha256=pinned_sha256)
    _, alerts_raw = _http_json_request(base_url, "/api/v2.0/alert/list", api_key, pinned_sha256=pinned_sha256)

    datasets_raw: Any = []
    disks_raw: Any = []
    temps_raw: Any = {}
    apps_raw: Any = []
    smb_raw: Any = []
    nfs_raw: Any = []
    snaps_raw: Any = []

    try:
        _, datasets_raw = _http_json_request(base_url, "/api/v2.0/pool/dataset?limit=256", api_key, pinned_sha256=pinned_sha256, timeout_sec=3.5)
    except NasRequestError:
        pass

    try:
        _, disks_raw = _http_json_request(base_url, "/api/v2.0/disk", api_key, pinned_sha256=pinned_sha256, timeout_sec=3.5)
    except NasRequestError:
        pass

    if isinstance(disks_raw, list) and disks_raw:
        names = [str(d.get("name")) for d in disks_raw[:16] if isinstance(d, dict) and d.get("name")]
        if names:
            try:
                st, tdata = _http_json_request(
                    base_url,
                    "/api/v2.0/disk/temperatures",
                    api_key,
                    method="POST",
                    body_obj={"names": names},
                    pinned_sha256=pinned_sha256,
                    timeout_sec=3.5,
                )
                if st == 200 and isinstance(tdata, dict):
                    temps_raw = tdata
            except NasRequestError:
                pass

    if full:
        for app_ep in ("/api/v2.0/app", "/api/v2.0/chart/release"):
            try:
                st, adata = _http_json_request(base_url, app_ep, api_key, pinned_sha256=pinned_sha256, timeout_sec=3.5)
                if st == 200 and isinstance(adata, list):
                    apps_raw = adata
                    break
            except NasRequestError:
                continue
        for ep, target in (("/api/v2.0/sharing/smb", "smb"), ("/api/v2.0/sharing/nfs", "nfs"), ("/api/v2.0/zfs/snapshot?limit=16", "snaps")):
            try:
                st, data = _http_json_request(base_url, ep, api_key, pinned_sha256=pinned_sha256, timeout_sec=3.5)
                if st == 200 and isinstance(data, list):
                    if target == "smb":
                        smb_raw = data
                    elif target == "nfs":
                        nfs_raw = data
                    else:
                        snaps_raw = data
            except NasRequestError:
                pass

        # Fallback: if the full dataset tree exceeded the 512 KiB safety cap (e.g. many SCALE app datasets),
        # query individual share datasets directly so per-share usage still resolves accurately.
        if not isinstance(datasets_raw, list) or not datasets_raw:
            fallback_ds: list[dict[str, Any]] = []
            seen_ids: set[str] = set()
            share_paths: list[str] = []
            for sh in (smb_raw if isinstance(smb_raw, list) else [])[:8]:
                if isinstance(sh, dict) and sh.get("path"):
                    share_paths.append(str(sh["path"]))
            for sh in (nfs_raw if isinstance(nfs_raw, list) else [])[:8]:
                if isinstance(sh, dict):
                    np = sh.get("path") or (sh.get("paths")[0] if isinstance(sh.get("paths"), list) and sh.get("paths") else "")
                    if np:
                        share_paths.append(str(np))
            for sp in share_paths:
                if len(seen_ids) >= 8:
                    break
                p = sp.strip().rstrip("/")
                if not p.startswith("/mnt/") or ".." in p:
                    continue
                ds_id = p[5:].strip("/")
                if not ds_id or ds_id in seen_ids or not SAFE_DATASET_ID_RE.match(ds_id):
                    continue
                seen_ids.add(ds_id)
                try:
                    st, ds_obj = _http_json_request(
                        base_url,
                        "/api/v2.0/pool/dataset/id/" + urllib.parse.quote(ds_id, safe=""),
                        api_key,
                        pinned_sha256=pinned_sha256,
                        timeout_sec=2.0,
                    )
                    if st == 200 and isinstance(ds_obj, dict):
                        fallback_ds.append(ds_obj)
                except NasRequestError:
                    continue
            if fallback_ds:
                datasets_raw = fallback_ds

    return normalize_snapshot(
        base_url=base_url,
        sys_info=sys_info,
        pools_raw=pools_raw,
        datasets_raw=datasets_raw,
        disks_raw=disks_raw,
        temps_raw=temps_raw,
        apps_raw=apps_raw,
        smb_raw=smb_raw,
        nfs_raw=nfs_raw,
        alerts_raw=alerts_raw,
        snaps_raw=snaps_raw,
    )


def cmd_status(cfg_path: str | None = None) -> dict[str, Any]:
    cfg, warn = read_private_config(cfg_path)
    if warn == "permissive_remediated":
        return {
            "ok": True,
            "configured": False,
            "url": "",
            "hasApiKey": False,
            "hasPin": False,
            "warning": "Config permissions were tightened to 0600; please re-save your TrueNAS API key.",
        }
    url = str(cfg.get("url") or "")
    has_key = bool(cfg.get("apiKey"))
    has_pin = bool(normalize_sha256(cfg.get("pinnedCertSha256") or ""))
    return {
        "ok": True,
        "configured": bool(url and has_key),
        "url": url,
        "hasApiKey": has_key,
        "hasPin": has_pin,
    }


def cmd_save_config(payload: dict[str, Any], cfg_path: str | None = None) -> dict[str, Any]:
    raw_url = str(payload.get("url") or "").strip()
    raw_key = str(payload.get("apiKey") or "").strip()
    raw_pin = normalize_sha256(payload.get("pinnedCertSha256") or "")

    norm_url, new_origin = normalize_base_url(raw_url)
    if not norm_url or not new_origin:
        return {"ok": False, "error": "Invalid TrueNAS URL. HTTPS (https://) is strictly required."}

    existing, warn = read_private_config(cfg_path)
    existing_origin = origin_key(str(existing.get("url") or "")) if existing else None
    same_origin = bool(existing_origin and existing_origin == new_origin and warn == "")

    effective_key = raw_key
    if not effective_key:
        if same_origin and existing.get("apiKey"):
            effective_key = str(existing["apiKey"])
        else:
            return {"ok": False, "error": "Enter a TrueNAS API key for this host."}

    effective_pin = raw_pin
    if not effective_pin and same_origin and existing.get("pinnedCertSha256"):
        effective_pin = normalize_sha256(str(existing["pinnedCertSha256"]))

    try:
        snap = _fetch_truenas_snapshot(norm_url, effective_key, effective_pin, full=True)
    except NasTlsUntrustedError as exc:
        return {
            "ok": False,
            "tlsUntrusted": True,
            "certInfo": exc.cert_info,
            "error": str(exc),
        }
    except NasRequestError as exc:
        return {"ok": False, "error": str(exc)}

    write_private_config(
        {
            "url": norm_url,
            "apiKey": effective_key,
            "pinnedCertSha256": effective_pin,
        },
        cfg_path,
    )
    return snap


def cmd_snapshot(full: bool = False, expected_url: str = "", cfg_path: str | None = None) -> dict[str, Any]:
    cfg, warn = read_private_config(cfg_path)
    if warn == "permissive_remediated":
        return {"ok": False, "configured": False, "error": "Config permissions were tightened to 0600; please re-save your API key."}
    url = str(cfg.get("url") or "")
    api_key = str(cfg.get("apiKey") or "")
    pin = normalize_sha256(str(cfg.get("pinnedCertSha256") or ""))
    if not url or not api_key:
        return {"ok": True, "configured": False, "pools": [], "disks": [], "apps": [], "shares": [], "alerts": [], "snapshots": [], "summary": {}}
    if expected_url:
        _, exp_origin = normalize_base_url(expected_url)
        saved_origin = origin_key(url)
        if not exp_origin or not saved_origin or exp_origin != saved_origin:
            return {"ok": False, "configured": True, "staleOrigin": True, "error": "Configured TrueNAS server changed."}
    try:
        return _fetch_truenas_snapshot(url, api_key, pin, full=full)
    except NasTlsUntrustedError as exc:
        return {"ok": False, "configured": True, "tlsUntrusted": True, "certInfo": exc.cert_info, "error": str(exc)}
    except NasRequestError as exc:
        return {"ok": False, "configured": True, "error": str(exc)}


def _run_bounded(argv: list[str], timeout: float = 2.5, max_bytes: int = MAX_SUBPROC_BYTES) -> tuple[int, str]:
    try:
        proc = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    except OSError:
        return 127, ""
    assert proc.stdout is not None
    sel = selectors.DefaultSelector()
    os.set_blocking(proc.stdout.fileno(), False)
    sel.register(proc.stdout.fileno(), selectors.EVENT_READ)
    chunks: list[bytes] = []
    total = 0
    deadline = time.monotonic() + max(0.3, timeout)
    try:
        while sel.get_map():
            rem = deadline - time.monotonic()
            if rem <= 0:
                proc.kill()
                proc.wait(timeout=1.0)
                return 124, ""
            ev = sel.select(timeout=min(0.15, rem))
            if not ev:
                if proc.poll() is not None:
                    break
                continue
            for key, _ in ev:
                try:
                    part = os.read(key.fileobj, 8192)
                except (BlockingIOError, OSError):
                    part = b""
                if not part:
                    sel.unregister(key.fileobj)
                    continue
                if total + len(part) > max_bytes:
                    proc.kill()
                    proc.wait(timeout=1.0)
                    return 122, ""
                chunks.append(part)
                total += len(part)
        try:
            rc = proc.wait(timeout=0.5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=1.0)
            rc = 124
        return int(rc), b"".join(chunks).decode("utf-8", errors="replace")
    finally:
        sel.close()
        try:
            proc.stdout.close()
        except OSError:
            pass
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=1.0)


def cmd_discover() -> dict[str, Any]:
    """On-demand local mDNS/hostname discovery for TrueNAS servers."""
    found: list[dict[str, str]] = []
    seen_urls: set[str] = set()

    def add_candidate(label: str, url: str) -> None:
        norm, _ = normalize_base_url(url)
        if norm and norm not in seen_urls:
            seen_urls.add(norm)
            found.append({"label": clean_text(label, 48), "url": norm})

    # 1. Resolve standard truenas.local hostname
    for host_cand in ("truenas.local", "freenas.local"):
        try:
            infos = socket.getaddrinfo(host_cand, 443, type=socket.SOCK_STREAM)
            if infos:
                ip = infos[0][4][0]
                add_candidate(f"{host_cand} ({ip})", f"https://{host_cand}")
        except OSError:
            pass

    # 2. Check local mDNS HTTPS services via avahi-browse if available
    avahi = shutil.which("avahi-browse")
    if avahi:
        rc, out = _run_bounded([avahi, "-r", "-t", "-p", "_https._tcp"], timeout=2.0)
        if rc == 0:
            for line in out.splitlines():
                parts = line.split(";")
                if len(parts) >= 9 and parts[0] == "=":
                    name = parts[3]
                    host = parts[6].rstrip(".")
                    addr = parts[7]
                    port = parts[8]
                    if "truenas" in name.lower() or "truenas" in host.lower() or "freenas" in name.lower():
                        target = host or addr
                        if target and port.isdigit():
                            p_int = int(port)
                            u = f"https://{target}" if p_int == 443 else f"https://{target}:{p_int}"
                            add_candidate(f"{name} ({addr})", u)

    return {"ok": True, "candidates": found[:8]}


def cmd_app_action(
    app_name: str,
    action: str,
    expected_url: str = "",
    read_only: bool = False,
    cfg_path: str | None = None,
) -> dict[str, Any]:
    if read_only:
        return {"ok": False, "error": "Read-only mode is enabled."}
    app = str(app_name or "").strip()
    act = str(action or "").strip().lower()
    if not APP_NAME_RE.match(app) or act not in ("start", "stop", "redeploy"):
        return {"ok": False, "error": "Invalid app name or action."}
    _, exp_origin = normalize_base_url(expected_url)
    if not exp_origin:
        return {"ok": False, "error": "Displayed server origin is required before running an app action."}
    cfg, warn = read_private_config(cfg_path)
    if warn or not cfg.get("url") or not cfg.get("apiKey"):
        return {"ok": False, "error": "TrueNAS server is not configured."}
    url = str(cfg["url"])
    saved_origin = origin_key(url)
    if not saved_origin or exp_origin != saved_origin:
        return {"ok": False, "staleOrigin": True, "error": "TrueNAS server changed before action ran; refresh and confirm again."}
    api_key = str(cfg["apiKey"])
    pin = normalize_sha256(str(cfg.get("pinnedCertSha256") or ""))
    try:
        st, _ = _http_json_request(
            url, f"/api/v2.0/app/{act}", api_key, method="POST",
            body_obj={"app_name": app}, pinned_sha256=pin, timeout_sec=8.0,
        )
        if st >= 400:
            return {"ok": False, "error": f"TrueNAS app {act} failed (HTTP {st})."}
        snap = _fetch_truenas_snapshot(url, api_key, pin, full=True)
        snap["actionApp"] = app
        snap["actionKind"] = act
        return snap
    except NasTlsUntrustedError as exc:
        return {"ok": False, "tlsUntrusted": True, "certInfo": exc.cert_info, "error": str(exc)}
    except NasRequestError as exc:
        return {"ok": False, "error": str(exc)}


def cmd_read_key_clipboard(
    argv_override: list[str] | None = None,
    timeout: float = 1.5,
    max_bytes: int = 512,
) -> dict[str, Any]:
    """Read a TrueNAS API key from clipboard with strict byte cap, deadline, and validation."""
    if argv_override is not None:
        argv = argv_override
    else:
        wl_paste = shutil.which("wl-paste")
        if not wl_paste:
            return {"ok": False, "error": "wl-paste is not installed."}
        argv = [wl_paste, "--no-newline", "--type", "text/plain"]
    rc, out = _run_bounded(argv, timeout=timeout, max_bytes=max_bytes)
    if rc == 124:
        return {"ok": False, "error": "Clipboard read timed out."}
    if rc == 122:
        return {"ok": False, "error": "Clipboard content exceeds API key size limit."}
    if rc != 0:
        return {"ok": False, "error": "Clipboard is empty or unreadable."}
    tok = out.strip()
    if not API_KEY_CLIP_RE.match(tok):
        return {"ok": False, "error": "Clipboard does not contain a valid TrueNAS API key."}
    return {"ok": True, "apiKey": tok}


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="nas_helper.py", add_help=False)
    sub = parser.add_subparsers(dest="cmd")
    sub.add_parser("status")
    p_snap = sub.add_parser("snapshot")
    p_snap.add_argument("--full", action="store_true")
    p_snap.add_argument("--expected-url", default="")
    sub.add_parser("save-config")
    sub.add_parser("clear-config")
    sub.add_parser("discover")
    sub.add_parser("read-key-clipboard")
    p_app = sub.add_parser("app-action")
    p_app.add_argument("--app", required=True)
    p_app.add_argument("--action", required=True)
    p_app.add_argument("--expected-url", required=True)
    p_app.add_argument("--read-only", action="store_true")

    try:
        ns = parser.parse_args(argv)
    except SystemExit:
        print(json.dumps({"ok": False, "error": "Invalid arguments."}))
        return 1

    if ns.cmd == "status":
        res = cmd_status()
    elif ns.cmd == "snapshot":
        res = cmd_snapshot(full=ns.full, expected_url=ns.expected_url)
    elif ns.cmd == "save-config":
        try:
            raw_in = sys.stdin.read(MAX_CONFIG_BYTES)
            payload = json.loads(raw_in) if raw_in.strip() else {}
            if not isinstance(payload, dict):
                payload = {}
        except ValueError:
            payload = {}
        res = cmd_save_config(payload)
    elif ns.cmd == "clear-config":
        ok_del, del_err = delete_private_config()
        if ok_del:
            res = {"ok": True, "configured": False}
        else:
            res = {"ok": False, "configured": os.path.exists(config_file_path()), "error": f"Could not remove saved credentials: {del_err}"}
    elif ns.cmd == "discover":
        res = cmd_discover()
    elif ns.cmd == "read-key-clipboard":
        res = cmd_read_key_clipboard()
    elif ns.cmd == "app-action":
        res = cmd_app_action(ns.app, ns.action, expected_url=ns.expected_url, read_only=ns.read_only)
    else:
        res = {"ok": False, "error": "Unknown command."}

    print(json.dumps(res, ensure_ascii=False))
    return 0 if res.get("ok") else 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
