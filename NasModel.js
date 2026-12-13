.pragma library

var WEB_URL_RE = /^https?:\/\/[A-Za-z0-9.\[\]:-]{1,180}(?:\/[A-Za-z0-9._~\/@-]{0,200})?$/

function isList(v) {
  return Array.isArray(v) || Boolean(v && typeof v === "object" && typeof v.length === "number")
}

function toArray(v) {
  if (!isList(v)) return []
  var out = []
  for (var i = 0; i < v.length; i++) out.push(v[i])
  return out
}

function truncateText(raw, maxLen) {
  var limit = maxLen > 0 ? maxLen : 120
  var s = String(raw === undefined || raw === null ? "" : raw)
    .replace(/[\x00-\x1f\x7f]+/g, " ")
    .trim()
  if (s.length <= limit) return s
  return s.slice(0, Math.max(1, limit - 1)) + "…"
}

function neutralizeMarkup(raw, maxLen) {
  var clean = truncateText(raw, maxLen || 160)
  return clean
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;")
}

function mergeInlineSettings(current, patch) {
  var out = {}
  if (current && typeof current === "object") {
    var keys = Object.keys(current)
    for (var i = 0; i < keys.length; i++) out[keys[i]] = current[keys[i]]
  }
  if (patch && typeof patch === "object") {
    var pkeys = Object.keys(patch)
    for (var j = 0; j < pkeys.length; j++) out[pkeys[j]] = patch[pkeys[j]]
  }
  return out
}

function sanitizeWebUrl(raw) {
  var s = String(raw || "").trim()
  if (!WEB_URL_RE.test(s) || s.indexOf("..") !== -1 || s.indexOf("@") !== -1) return ""
  return s
}

function formatBytes(rawBytes) {
  var b = Number(rawBytes) || 0
  if (b <= 0) return "0 B"
  var units = ["B", "KiB", "MiB", "GiB", "TiB", "PiB"]
  var idx = 0
  while (b >= 1024 && idx < units.length - 1) {
    b /= 1024
    idx++
  }
  return (b >= 100 || idx === 0 ? Math.round(b) : b.toFixed(1)) + " " + units[idx]
}

function formatUptime(sec) {
  var s = Math.max(0, Math.floor(Number(sec) || 0))
  if (s <= 0) return ""
  var d = Math.floor(s / 86400)
  var h = Math.floor((s % 86400) / 3600)
  var m = Math.floor((s % 3600) / 60)
  if (d > 0) return d + "d " + h + "h"
  if (h > 0) return h + "h " + m + "m"
  return m + "m"
}

function formatAge(epochSec, nowEpochSec) {
  var t = Number(epochSec) || 0
  var now = Number(nowEpochSec) || 0
  if (t <= 0 || now <= 0) return ""
  var diff = Math.max(0, Math.floor(now - t))
  if (diff < 60) return "now"
  if (diff < 3600) return Math.floor(diff / 60) + "m"
  if (diff < 86400) return Math.floor(diff / 3600) + "h"
  return Math.floor(diff / 86400) + "d"
}

function normalizeOriginKey(raw) {
  var s = String(raw || "").trim()
  var m = /^https:\/\/(\[[0-9a-fA-F:]+\]|[A-Za-z0-9.-]+)(?::(\d{1,5}))?(?:\/|$)/.exec(s)
  if (!m) return ""
  var host = m[1].toLowerCase()
  var port = m[2] ? Number(m[2]) : 443
  if (!(port >= 1 && port <= 65535)) return ""
  return "https://" + host + ":" + port
}

function appConfirmKey(serverUrl, appName, action) {
  var orig = normalizeOriginKey(serverUrl)
  var a = String(appName || "").trim()
  var act = String(action || "").trim().toLowerCase()
  if (!orig || !a || (act !== "start" && act !== "stop" && act !== "redeploy")) return ""
  return "app:" + orig + ":" + a + ":" + act
}

function resolveAppActionConfirm(armedKey, serverUrl, appName, currentState, action) {
  var st = String(currentState || "").toUpperCase()
  var isRunning = st === "RUNNING" || st === "ACTIVE"
  var act = String(action || "").trim().toLowerCase()
  // Reject stale state flips between clicks!
  if (act === "start" && isRunning) return { execute: false, nextArmedKey: "" }
  if ((act === "stop" || act === "redeploy") && !isRunning) return { execute: false, nextArmedKey: "" }
  var key = appConfirmKey(serverUrl, appName, act)
  if (!key) return { execute: false, nextArmedKey: "" }
  if (armedKey === key) return { execute: true, nextArmedKey: "" }
  return { execute: false, nextArmedKey: key }
}

function computeBarState(configured, summary, warnUsagePct, warnTempC) {
  if (!configured) return "idle"
  var s = summary || {}
  if (Number(s.degradedPools) > 0 || Number(s.criticalAlerts) > 0) return "critical"
  if (
    Number(s.warningAlerts) > 0 ||
    Number(s.maxUsagePct) >= (Number(warnUsagePct) || 85) ||
    (Number(s.maxTempC) >= (Number(warnTempC) || 50))
  ) {
    return "warning"
  }
  return "ok"
}

function buildBarTooltip(configured, server, summary, labels) {
  var L = labels || {}
  var lines = [neutralizeMarkup(L.title || "NasLens", 48)]
  if (!configured) {
    lines.push(neutralizeMarkup(L.unconfigured || "Not configured — click to connect TrueNAS", 100))
  } else {
    var host = (server && server.hostname) || "TrueNAS"
    var s = summary || {}
    var alerts = Number(s.alertCount) || 0
    var degraded = Number(s.degradedPools) || 0
    if (alerts > 0 || degraded > 0) {
      lines.push(neutralizeMarkup(
        String(L.attention || "%1 · %2 alerts · %3 degraded")
          .replace("%1", host)
          .replace("%2", String(alerts))
          .replace("%3", String(degraded)),
        110
      ))
    } else {
      var pct = Number(s.totalCapacityBytes) > 0 ? (Number(s.totalUsagePct) || 0) : (Number(s.maxUsagePct) || 0)
      lines.push(neutralizeMarkup(
        String(L.healthy || "%1 · %2 pools · %3% used")
          .replace("%1", host)
          .replace("%2", String(Number(s.totalPools) || 0))
          .replace("%3", String(pct)),
        110
      ))
    }
  }
  if (L.hint) lines.push(neutralizeMarkup(L.hint, 120))
  return lines.join("\n")
}

function buildDemoState() {
  var now = 1797056400
  var TiB = 1024 * 1024 * 1024 * 1024
  var GiB = 1024 * 1024 * 1024
  return {
    configured: true,
    nowEpochSec: now,
    server: {
      url: "https://truenas.local",
      hostname: "truenas-scale",
      version: "TrueNAS-SCALE-24.10.2",
      uptimeSec: 18 * 86400 + 7 * 3600,
      cores: 8,
      load1m: 1.42,
      loadPct: 18,
      physMemBytes: 64 * GiB
    },
    pools: [
      {
        name: "tank",
        status: "ONLINE",
        healthy: true,
        usedBytes: Math.round(14.8 * TiB),
        freeBytes: Math.round(9.2 * TiB),
        totalBytes: Math.round(24.0 * TiB),
        usedPct: 62,
        diskCount: 4,
        scrubState: "FINISHED"
      },
      {
        name: "nvme-apps",
        status: "ONLINE",
        healthy: true,
        usedBytes: Math.round(780 * GiB),
        freeBytes: Math.round(1080 * GiB),
        totalBytes: Math.round(1860 * GiB),
        usedPct: 42,
        diskCount: 2,
        scrubState: "FINISHED"
      }
    ],
    disks: [
      { name: "sda", model: "ST12000VN0008", sizeBytes: 12 * TiB, pool: "tank", type: "HDD", tempC: 36 },
      { name: "sdb", model: "ST12000VN0008", sizeBytes: 12 * TiB, pool: "tank", type: "HDD", tempC: 37 },
      { name: "sdc", model: "ST12000VN0008", sizeBytes: 12 * TiB, pool: "tank", type: "HDD", tempC: 35 },
      { name: "nvme0n1", model: "Samsung 990 PRO 2TB", sizeBytes: 2 * TiB, pool: "nvme-apps", type: "SSD", tempC: 41 }
    ],
    apps: [
      { name: "plex", state: "RUNNING", version: "1.41.4", upgradeAvailable: false, portalUrl: "https://truenas.local:32400" },
      { name: "immich", state: "RUNNING", version: "1.126.1", upgradeAvailable: true, portalUrl: "https://truenas.local:30041" },
      { name: "home-assistant", state: "RUNNING", version: "2025.2.4", upgradeAvailable: false, portalUrl: "https://truenas.local:8123" },
      { name: "syncthing", state: "STOPPED", version: "1.29.2", upgradeAvailable: false, portalUrl: "" }
    ],
    shares: [
      { protocol: "SMB", name: "Media", path: "/mnt/tank/media", enabled: true, usedBytes: Math.round(10.0 * TiB), totalBytes: Math.round(19.2 * TiB), usedPct: 52 },
      { protocol: "SMB", name: "Backups", path: "/mnt/tank/backups", enabled: true, usedBytes: Math.round(3.0 * TiB), totalBytes: Math.round(5.0 * TiB), usedPct: 60 },
      { protocol: "NFS", name: "proxmox-isos", path: "/mnt/tank/proxmox-isos", enabled: true, usedBytes: Math.round(1.8 * TiB), totalBytes: Math.round(11.0 * TiB), usedPct: 16 }
    ],
    alerts: [
      { level: "WARNING", message: "App update available for immich (1.126.1 → 1.127.0)", epoch: now - 3600 }
    ],
    snapshots: [
      { id: "tank/backups@auto-2026-12-12_00-00", dataset: "tank/backups", name: "auto-2026-12-12_00-00", usedBytes: 184 * 1024 * 1024, epoch: now - 900 },
      { id: "nvme-apps/ix-apps@auto-2026-12-11_23-00", dataset: "nvme-apps/ix-apps", name: "auto-2026-12-11_23-00", usedBytes: 62 * 1024 * 1024, epoch: now - 4500 },
      { id: "tank/media@auto-2026-12-11_00-00", dataset: "tank/media", name: "auto-2026-12-11_00-00", usedBytes: 12 * 1024 * 1024, epoch: now - 86400 }
    ],
    summary: {
      totalPools: 2,
      degradedPools: 0,
      maxUsagePct: 62,
      totalUsedBytes: Math.round(15.56 * TiB),
      totalCapacityBytes: Math.round(25.82 * TiB),
      totalUsagePct: 60,
      maxTempC: 41,
      runningApps: 3,
      totalApps: 4,
      totalShares: 3,
      alertCount: 1,
      criticalAlerts: 0,
      warningAlerts: 1
    }
  }
}
