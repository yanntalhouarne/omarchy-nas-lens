import assert from "node:assert/strict"
import fs from "node:fs"
import path from "node:path"
import vm from "node:vm"
import { fileURLToPath } from "node:url"

const __dirname = path.dirname(fileURLToPath(import.meta.url))
const ROOT = path.resolve(__dirname, "..")

function loadModel() {
  const src = fs.readFileSync(path.join(ROOT, "NasModel.js"), "utf8").replace(/^\s*\.pragma\s+library\s*$/m, "")
  const sandbox = {}
  vm.createContext(sandbox)
  vm.runInContext(src, sandbox, { filename: "NasModel.js" })
  return sandbox
}

const M = loadModel()

// 1. Formatting & URL sanitization
assert.equal(M.formatBytes(0), "0 B")
assert.equal(M.formatBytes(1024 * 1024 * 1024), "1.0 GiB")
assert.equal(M.formatUptime(90061), "1d 1h")
assert.equal(M.formatAge(1000, 1030), "now")
assert.equal(M.formatAge(1000, 4600), "1h")
assert.equal(M.sanitizeWebUrl("https://truenas.local:8443/ui"), "https://truenas.local:8443/ui")
assert.equal(M.sanitizeWebUrl("javascript:alert(1)"), "")
assert.equal(M.sanitizeWebUrl("https://user:pass@truenas.local/"), "")
assert.equal(M.sanitizeWebUrl("https://truenas.local/../etc"), "")

// 2. Bar state & tooltip neutralization
const demo = M.buildDemoState()
assert.equal(demo.summary.totalUsagePct, 60)
assert.ok(demo.summary.totalCapacityBytes > demo.summary.totalUsedBytes)
assert.equal(demo.shares[0].usedPct, 52)
assert.equal(demo.shares[1].usedPct, 60)
assert.equal(demo.shares[2].usedPct, 16)
assert.equal(M.computeBarState(false, demo.summary, 85, 50), "idle")
assert.equal(M.computeBarState(true, demo.summary, 85, 50), "warning")
assert.equal(M.computeBarState(true, { degradedPools: 1, criticalAlerts: 0, warningAlerts: 0, maxUsagePct: 40, maxTempC: 35 }, 85, 50), "critical")
assert.equal(M.computeBarState(true, { degradedPools: 0, criticalAlerts: 0, warningAlerts: 0, maxUsagePct: 50, maxTempC: 38 }, 85, 50), "ok")
assert.equal(M.computeBarState(true, { degradedPools: 0, criticalAlerts: 0, warningAlerts: 0, maxUsagePct: 86, maxTempC: 38 }, 85, 50), "warning")
assert.equal(M.computeBarState(true, { degradedPools: 0, criticalAlerts: 0, warningAlerts: 0, maxUsagePct: 40, maxTempC: 52 }, 85, 50), "warning")

const healthyTip = M.buildBarTooltip(true, { hostname: "nas" }, { totalPools: 2, degradedPools: 0, alertCount: 0, maxUsagePct: 75, totalCapacityBytes: 1000, totalUsagePct: 60 }, {
  title: "NasLens",
  healthy: "%1 · %2 pools · %3% used",
  hint: "Click"
})
assert.ok(healthyTip.includes("nas · 2 pools · 60% used"))

const tip = M.buildBarTooltip(true, { hostname: "<b>nas</b>" }, demo.summary, {
  title: "NasLens",
  attention: "%1 · %2 alerts · %3 degraded",
  hint: "Click"
})
assert.ok(tip.includes("&lt;b&gt;nas&lt;/b&gt; · 1 alerts · 0 degraded"))

// 2b. Origin- & action-bound 2-click SCALE app confirmation & state-flip / server-switch rejection
const srvA = "https://nas-a.local"
const srvB = "https://nas-b.local"
const armStop = M.resolveAppActionConfirm("", srvA, "plex", "RUNNING", "stop")
assert.equal(armStop.execute, false)
assert.equal(armStop.nextArmedKey, "app:https://nas-a.local:443:plex:stop")
// State flipped to STOPPED before second click -> MUST reject & clear!
const flip = M.resolveAppActionConfirm(armStop.nextArmedKey, srvA, "plex", "STOPPED", "stop")
assert.equal(flip.execute, false)
assert.equal(flip.nextArmedKey, "")
// Different server with identically named app -> re-arms for srvB, NEVER executes on srvA key!
const switched = M.resolveAppActionConfirm(armStop.nextArmedKey, srvB, "plex", "RUNNING", "stop")
assert.equal(switched.execute, false)
assert.equal(switched.nextArmedKey, "app:https://nas-b.local:443:plex:stop")
// Different app -> re-arms, never executes
const other = M.resolveAppActionConfirm(armStop.nextArmedKey, srvA, "immich", "RUNNING", "stop")
assert.equal(other.execute, false)
assert.equal(other.nextArmedKey, "app:https://nas-a.local:443:immich:stop")
// Exact server + app + state + action match executes
const okStop = M.resolveAppActionConfirm(armStop.nextArmedKey, srvA, "plex", "RUNNING", "stop")
assert.equal(okStop.execute, true)
assert.equal(okStop.nextArmedKey, "")

// 3. Static QML safety audit
for (const fname of ["BarWidget.qml", "NasPanelContent.qml", "NasLensIcon.qml", "PlainText.qml"]) {
  const src = fs.readFileSync(path.join(ROOT, fname), "utf8")
  assert.ok(!src.includes("IconButton"), `${fname} must not reference non-existent IconButton`)
  assert.ok(!src.includes("pluginSettings"), `${fname} must use setting(...) not pluginSettings`)
  assert.ok(!/\bText\s*\{/.test(src) || fname === "PlainText.qml", `${fname} must use PlainText instead of raw Text`)
}

// 4. 7-locale i18n parity audit
const locales = ["en", "da", "de", "es", "fr", "ja", "pt-BR"]
const enKeys = Object.keys(JSON.parse(fs.readFileSync(path.join(ROOT, "i18n/en.json"), "utf8"))).sort()
for (const loc of locales) {
  const data = JSON.parse(fs.readFileSync(path.join(ROOT, `i18n/${loc}.json`), "utf8"))
  assert.deepEqual(Object.keys(data).sort(), enKeys, `i18n/${loc}.json keys must match en.json`)
  for (const k of enKeys) {
    assert.ok(typeof data[k] === "string" && data[k].trim().length > 0, `i18n/${loc}.json:${k} must be non-empty`)
  }
}

console.log("nas_model_test.mjs: ALL TESTS PASSED")
