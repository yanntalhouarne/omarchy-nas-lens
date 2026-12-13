import QtQuick
import QtQuick.Layouts
import Quickshell
import Quickshell.Io
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "NasModel.js" as Model

// NasLens: Read-only TrueNAS SCALE & CORE cockpit for Omarchy.
BarWidget {
  id: root

  property bool popupOpen: false
  property string activeTab: "pools" // "pools" | "services" | "alerts"
  property bool setupOpen: false
  property bool demoMode: false
  property string previewBarDisplay: ""

  readonly property string barDisplayMode: previewBarDisplay || String(setting("barDisplay", "icon") || "icon")
  readonly property int refreshIntervalSec: Math.max(10, Math.min(300, Math.round(Number(setting("refreshIntervalSec", 30)) || 30)))
  readonly property int warnUsagePct: Math.max(50, Math.min(98, Math.round(Number(setting("warnUsagePct", 85)) || 85)))
  readonly property int warnTempC: Math.max(35, Math.min(75, Math.round(Number(setting("warnTempC", 50)) || 50)))
  readonly property bool readOnlyMode: setting("readOnlyMode", false) === true
  readonly property bool desktopNotifications: setting("desktopNotifications", false) === true

  property bool configured: false
  property bool pollSuppressed: false
  property int configEpoch: 0
  property string savedUrl: ""
  property bool hasSavedKey: false
  property int nowEpochSec: 0
  property var serverInfo: ({ url: "", hostname: "", version: "", uptimeSec: 0, cores: 0, load1m: 0, loadPct: 0, physMemBytes: 0 })
  property var poolsList: []
  property var disksList: []
  property var appsList: []
  property var sharesList: []
  property var alertsList: []
  property var snapshotsList: []
  property var summaryInfo: ({ totalPools: 0, degradedPools: 0, maxUsagePct: 0, totalUsedBytes: 0, totalCapacityBytes: 0, totalUsagePct: 0, maxTempC: -1, runningApps: 0, totalApps: 0, totalShares: 0, alertCount: 0, criticalAlerts: 0, warningAlerts: 0 })
  property var discoveredHosts: []
  property var untrustedCertInfo: null
  property string pendingSaveUrl: ""
  property string pendingSaveKey: ""
  property string pastedApiKey: ""
  property string lastNotifySignature: ""

  property bool loadingSnapshot: false
  property bool savingConfig: false
  property bool discovering: false
  property bool runningAppAction: false
  property string lastError: ""
  property string toastText: ""
  property bool toastIsError: false

  readonly property var demoData: demoMode ? Model.buildDemoState() : null
  readonly property bool effectiveConfigured: (demoMode && demoData) ? demoData.configured : configured
  readonly property int effectiveNowEpoch: (demoMode && demoData) ? demoData.nowEpochSec : nowEpochSec
  readonly property var effectiveServer: (demoMode && demoData) ? demoData.server : serverInfo
  readonly property var effectivePools: (demoMode && demoData) ? demoData.pools : poolsList
  readonly property var effectiveDisks: (demoMode && demoData) ? demoData.disks : disksList
  readonly property var effectiveApps: (demoMode && demoData) ? demoData.apps : appsList
  readonly property var effectiveShares: (demoMode && demoData) ? demoData.shares : sharesList
  readonly property var effectiveAlerts: (demoMode && demoData) ? demoData.alerts : alertsList
  readonly property var effectiveSnapshots: (demoMode && demoData) ? demoData.snapshots : snapshotsList
  readonly property var effectiveSummary: (demoMode && demoData) ? demoData.summary : summaryInfo

  readonly property string barState: Model.computeBarState(effectiveConfigured, effectiveSummary, warnUsagePct, warnTempC)
  readonly property bool showBarPill: barDisplayMode === "pill" && !vertical && effectiveConfigured

  readonly property string pluginDir: {
    var u = String(Qt.resolvedUrl("."))
    if (u.indexOf("file://") === 0) u = u.slice(7)
    return u.replace(/\/+$/, "")
  }
  readonly property string helperPath: pluginDir + "/helpers/nas_helper.py"

  implicitWidth: button.implicitWidth
  implicitHeight: button.implicitHeight

  Commons.Translations {
    id: strings
    directory: Qt.resolvedUrl("i18n").toString()
  }

  function _showToast(msg, isErr) {
    toastText = Model.truncateText(msg, 140)
    toastIsError = Boolean(isErr)
    if (toastText) toastTimer.restart()
  }

  function _persistPatch(patch) {
    var next = Model.mergeInlineSettings(root.settings, patch)
    next.id = root.moduleName
    root.settings = next
    if (root.bar && root.bar.shell && typeof root.bar.shell.updateEntryInline === "function") {
      root.bar.shell.updateEntryInline(root.moduleName, next)
    }
  }

  function setBarDisplay(mode) {
    var next = mode === "pill" ? "pill" : "icon"
    if (demoMode) {
      previewBarDisplay = next
      return
    }
    _persistPatch({ barDisplay: next })
  }

  function _applySnapshotData(d) {
    root.configured = Boolean(d.configured)
    if (d.nowEpochSec) root.nowEpochSec = Number(d.nowEpochSec) || 0
    if (d.server) {
      root.serverInfo = d.server
      if (d.server.url) root.savedUrl = String(d.server.url)
    }
    root.poolsList = d.pools || []
    root.disksList = d.disks || []
    root.appsList = d.apps || []
    root.sharesList = d.shares || []
    root.alertsList = d.alerts || []
    root.snapshotsList = d.snapshots || []
    if (d.summary) root.summaryInfo = d.summary
    root.lastError = ""
    root.untrustedCertInfo = null
    if (root.desktopNotifications && !root.demoMode && d.summary) {
      var deg = Number(d.summary.degradedPools) || 0
      var hot = Number(d.summary.maxTempC) >= root.warnTempC ? Number(d.summary.maxTempC) : 0
      var sig = deg > 0 ? ("deg:" + deg) : (hot > 0 ? ("hot:" + hot) : "")
      if (sig && sig !== root.lastNotifySignature) {
        root.lastNotifySignature = sig
        var host = (d.server && d.server.hostname) || "TrueNAS"
        var body = deg > 0
          ? strings.t("notify.degraded").arg(host).arg(deg)
          : strings.t("notify.hotDrive").arg(host).arg(hot)
        Quickshell.execDetached(["notify-send", "--app-name=NasLens", "--", strings.t("plugin.name"), Model.truncateText(body, 140)])
      } else if (!sig) {
        root.lastNotifySignature = ""
      }
    }
  }

  function open(tab) {
    if (tab) activeTab = tab
    popupOpen = true
    if (!demoMode) {
      if (!configured) setupOpen = true
      refreshSnapshot(true)
    }
  }

  function close() {
    popupOpen = false
    pendingSaveKey = ""
  }

  function checkStatus() {
    if (demoMode || statusProc.running) return
    statusProc.buf = ""
    statusProc.reqEpoch = root.configEpoch
    statusProc.command = ["python3", "-B", helperPath, "status"]
    statusProc.running = true
  }

  function _cancelInFlightOps() {
    snapshotWatchdog.stop()
    if (snapshotProc.running) {
      snapshotProc.running = false
      snapshotProc.buf = ""
    }
    loadingSnapshot = false
    appWatchdog.stop()
    if (appProc.running) {
      appProc.running = false
      appProc.buf = ""
    }
    runningAppAction = false
  }

  function refreshSnapshot(full) {
    if (demoMode || !configured || pollSuppressed || savingConfig || clearProc.running || snapshotProc.running) return
    var expUrl = String(savedUrl || (serverInfo && serverInfo.url) || "")
    var expOrigin = Model.normalizeOriginKey(expUrl)
    loadingSnapshot = true
    snapshotProc.buf = ""
    snapshotProc.reqEpoch = root.configEpoch
    snapshotProc.reqOrigin = expOrigin
    var cmd = ["python3", "-B", helperPath, "snapshot"]
    if (full) cmd.push("--full")
    if (expUrl) {
      cmd.push("--expected-url")
      cmd.push(expUrl)
    }
    snapshotProc.command = cmd
    snapshotProc.running = true
    snapshotWatchdog.restart()
  }

  function saveConfig(url, apiKey, pinnedSha256) {
    if (demoMode || saveProc.running) return
    configEpoch++
    _cancelInFlightOps()
    savingConfig = true
    lastError = ""
    pendingSaveUrl = String(url || "").trim()
    pendingSaveKey = String(apiKey || "").trim()
    saveProc.buf = ""
    saveProc.reqEpoch = root.configEpoch
    saveProc.payload = JSON.stringify({
      url: pendingSaveUrl,
      apiKey: pendingSaveKey,
      pinnedCertSha256: String(pinnedSha256 || "")
    }) + "\n"
    saveProc.stdinEnabled = true
    saveProc.command = ["python3", "-B", helperPath, "save-config"]
    saveProc.running = true
    saveWatchdog.restart()
  }

  function trustAndPinCert() {
    if (!untrustedCertInfo || !untrustedCertInfo.sha256) return
    saveConfig(pendingSaveUrl || savedUrl, pendingSaveKey, untrustedCertInfo.sha256)
  }

  function disconnectServer() {
    if (demoMode || clearProc.running) return
    configEpoch++
    _cancelInFlightOps()
    clearProc.buf = ""
    clearProc.command = ["python3", "-B", helperPath, "clear-config"]
    clearProc.running = true
  }

  function discoverLan() {
    if (demoMode || discoverProc.running) return
    discovering = true
    discoverProc.buf = ""
    discoverProc.command = ["python3", "-B", helperPath, "discover"]
    discoverProc.running = true
  }

  function pasteApiKey() {
    if (demoMode || pasteKeyProc.running) return
    lastError = ""
    pasteKeyProc.buf = ""
    pasteKeyProc.command = ["python3", "-B", helperPath, "read-key-clipboard"]
    pasteKeyProc.running = true
    pasteKeyWatchdog.restart()
  }

  function runAppAction(expectedServerUrl, appName, action) {
    if (readOnlyMode || !appName || !action) return
    if (demoMode) {
      _showToast(strings.t("toast.appAction").arg(action).arg(appName), false)
      return
    }
    if (savingConfig || clearProc.running || appProc.running) return
    var expUrl = String(expectedServerUrl || "").trim()
    var expOrig = Model.normalizeOriginKey(expUrl)
    var curOrig = Model.normalizeOriginKey(root.savedUrl)
    var dispOrig = Model.normalizeOriginKey(root.serverInfo && root.serverInfo.url)
    if (!expOrig || (curOrig && expOrig !== curOrig) || (dispOrig && expOrig !== dispOrig)) {
      root.lastError = strings.t("error.requestFailed")
      root.refreshSnapshot(true)
      return
    }
    runningAppAction = true
    lastError = ""
    appProc.buf = ""
    appProc.reqEpoch = root.configEpoch
    appProc.reqOrigin = expOrig
    var cmd = ["python3", "-B", helperPath, "app-action", "--app", String(appName), "--action", String(action), "--expected-url", expUrl]
    if (readOnlyMode) cmd.push("--read-only")
    appProc.command = cmd
    appProc.running = true
    appWatchdog.restart()
  }

  function openWebUrl(rawUrl) {
    var url = Model.sanitizeWebUrl(rawUrl)
    if (!url) return
    if (demoMode) {
      _showToast(url, false)
      return
    }
    Quickshell.execDetached(["xdg-open", url])
  }

  Component.onCompleted: {
    if (!demoMode) checkStatus()
  }

  Component.onDestruction: {
    snapshotWatchdog.stop()
    saveWatchdog.stop()
    pasteKeyWatchdog.stop()
    appWatchdog.stop()
    if (statusProc.running) statusProc.running = false
    if (snapshotProc.running) snapshotProc.running = false
    if (saveProc.running) {
      saveProc.payload = ""
      saveProc.stdinEnabled = false
      saveProc.running = false
    }
    if (discoverProc.running) discoverProc.running = false
    if (clearProc.running) clearProc.running = false
    if (pasteKeyProc.running) pasteKeyProc.running = false
    if (appProc.running) appProc.running = false
  }

  Timer {
    id: pollTimer
    interval: root.refreshIntervalSec * 1000
    repeat: true
    running: !root.demoMode && root.configured && !root.pollSuppressed
    onTriggered: root.refreshSnapshot(root.popupOpen)
  }

  Timer {
    id: snapshotWatchdog
    interval: 16000
    onTriggered: {
      if (snapshotProc.running) {
        snapshotProc.running = false
        snapshotProc.buf = ""
        root.loadingSnapshot = false
        root.lastError = strings.t("error.requestFailed")
      }
    }
  }

  Timer {
    id: saveWatchdog
    interval: 16000
    onTriggered: {
      if (saveProc.running) {
        saveProc.payload = ""
        saveProc.stdinEnabled = false
        saveProc.running = false
        saveProc.buf = ""
        root.savingConfig = false
        root.lastError = strings.t("error.requestFailed")
      }
    }
  }

  Timer {
    id: toastTimer
    interval: 3200
    onTriggered: {
      root.toastText = ""
      root.toastIsError = false
    }
  }

  Process {
    id: statusProc
    property string buf: ""
    property int reqEpoch: -1
    stdout: SplitParser { onRead: function(line) { statusProc.buf += line } }
    onExited: function() {
      var raw = statusProc.buf
      statusProc.buf = ""
      if (statusProc.reqEpoch !== root.configEpoch) return
      if (!raw) return
      try {
        var d = JSON.parse(raw)
        if (!d) return
        root.configured = Boolean(d.configured)
        root.savedUrl = String(d.url || "")
        root.hasSavedKey = Boolean(d.hasApiKey)
        if (d.warning) root.lastError = String(d.warning)
        if (root.configured) root.refreshSnapshot(false)
      } catch (e) {}
    }
  }

  Process {
    id: snapshotProc
    property string buf: ""
    property int reqEpoch: -1
    property string reqOrigin: ""
    stdout: SplitParser { onRead: function(line) { snapshotProc.buf += line } }
    onExited: function() {
      snapshotWatchdog.stop()
      root.loadingSnapshot = false
      var raw = snapshotProc.buf
      snapshotProc.buf = ""
      if (snapshotProc.reqEpoch !== root.configEpoch) return
      if (!raw) return
      try {
        var d = JSON.parse(raw)
        if (!d || d.staleOrigin) return
        if (d.ok) {
          var resOrig = Model.normalizeOriginKey(d.server && d.server.url)
          var curOrig = Model.normalizeOriginKey(root.savedUrl)
          if (snapshotProc.reqOrigin && resOrig && resOrig !== snapshotProc.reqOrigin) return
          if (curOrig && resOrig && resOrig !== curOrig) return
          root._applySnapshotData(d)
        } else {
          if (d.tlsUntrusted && d.certInfo) {
            root.untrustedCertInfo = d.certInfo
            root.setupOpen = true
          }
          root.lastError = String(d.error || strings.t("error.requestFailed"))
        }
      } catch (e) {}
    }
  }

  Process {
    id: saveProc
    property string buf: ""
    property string payload: ""
    property int reqEpoch: -1
    stdout: SplitParser { onRead: function(line) { saveProc.buf += line } }
    onStarted: {
      if (stdinEnabled && payload) {
        write(payload)
        payload = ""
        stdinEnabled = false
      }
    }
    onExited: function() {
      saveWatchdog.stop()
      root.savingConfig = false
      var raw = saveProc.buf
      saveProc.buf = ""
      if (saveProc.reqEpoch !== root.configEpoch) return
      if (!raw) {
        root.lastError = strings.t("error.requestFailed")
        return
      }
      try {
        var d = JSON.parse(raw)
        if (!d) return
        if (d.ok) {
          var wasPinned = Boolean(root.untrustedCertInfo)
          root.configEpoch++
          root.pollSuppressed = false
          root._applySnapshotData(d)
          root.hasSavedKey = true
          root.pendingSaveKey = ""
          root.setupOpen = false
          var host = (d.server && d.server.hostname) || root.savedUrl
          root._showToast(wasPinned ? strings.t("toast.pinned").arg(host) : strings.t("toast.saved").arg(host), false)
        } else if (d.tlsUntrusted && d.certInfo) {
          root.untrustedCertInfo = d.certInfo
          root.lastError = ""
        } else {
          root.untrustedCertInfo = null
          root.lastError = String(d.error || strings.t("error.requestFailed"))
        }
      } catch (e) {
        root.lastError = strings.t("error.requestFailed")
      }
    }
  }

  Process {
    id: clearProc
    property string buf: ""
    stdout: SplitParser { onRead: function(line) { clearProc.buf += line } }
    onExited: function(code) {
      var d = null
      try { d = JSON.parse(clearProc.buf || "{}") } catch (e) {}
      if (code === 0 && d && d.ok) {
        root.configEpoch++
        root.configured = false
        root.pollSuppressed = false
        root.savedUrl = ""
        root.hasSavedKey = false
        root.pendingSaveUrl = ""
        root.pendingSaveKey = ""
        root.untrustedCertInfo = null
        root.serverInfo = ({ url: "", hostname: "", version: "", uptimeSec: 0 })
        root.poolsList = []
        root.disksList = []
        root.appsList = []
        root.sharesList = []
        root.alertsList = []
        root.snapshotsList = []
        root.summaryInfo = ({ totalPools: 0, degradedPools: 0, maxUsagePct: 0, maxTempC: -1, runningApps: 0, totalApps: 0, totalShares: 0, alertCount: 0, criticalAlerts: 0, warningAlerts: 0 })
        root.lastError = ""
        root.setupOpen = true
        root._showToast(strings.t("toast.disconnected"), false)
      } else {
        root.pollSuppressed = true
        root.lastError = (d && d.error) ? String(d.error) : strings.t("error.requestFailed")
      }
    }
  }

  Timer {
    id: pasteKeyWatchdog
    interval: 4000
    onTriggered: {
      if (pasteKeyProc.running) {
        pasteKeyProc.running = false
        pasteKeyProc.buf = ""
        root.lastError = strings.t("error.requestFailed")
      }
    }
  }

  Timer {
    id: appWatchdog
    interval: 16000
    onTriggered: {
      if (appProc.running) {
        appProc.running = false
        appProc.buf = ""
        root.runningAppAction = false
        root.lastError = strings.t("error.requestFailed")
      }
    }
  }

  Process {
    id: pasteKeyProc
    property string buf: ""
    stdout: SplitParser { onRead: function(line) { pasteKeyProc.buf += line } }
    onExited: function(code) {
      pasteKeyWatchdog.stop()
      var d = null
      try { d = JSON.parse(pasteKeyProc.buf || "{}") } catch (e) {}
      if (code === 0 && d && d.ok && d.apiKey) {
        root.lastError = ""
        root.pastedApiKey = ""
        root.pastedApiKey = String(d.apiKey)
      } else {
        root.lastError = (d && d.error) ? String(d.error) : strings.t("error.requestFailed")
      }
    }
  }

  Process {
    id: appProc
    property string buf: ""
    property int reqEpoch: -1
    property string reqOrigin: ""
    stdout: SplitParser { onRead: function(line) { appProc.buf += line } }
    onExited: function(code) {
      appWatchdog.stop()
      root.runningAppAction = false
      var raw = appProc.buf
      appProc.buf = ""
      if (appProc.reqEpoch !== root.configEpoch) return
      var d = null
      try { d = JSON.parse(raw || "{}") } catch (e) {}
      if (code === 0 && d && d.ok) {
        var resOrig = Model.normalizeOriginKey(d.server && d.server.url)
        var curOrig = Model.normalizeOriginKey(root.savedUrl)
        if (appProc.reqOrigin && resOrig && resOrig !== appProc.reqOrigin) return
        if (curOrig && resOrig && resOrig !== curOrig) return
        root._applySnapshotData(d)
        root._showToast(strings.t("toast.appAction").arg(d.actionKind || "").arg(d.actionApp || ""), false)
      } else {
        if (d && d.tlsUntrusted && d.certInfo) {
          root.untrustedCertInfo = d.certInfo
          root.setupOpen = true
        }
        root.lastError = (d && d.error) ? String(d.error) : strings.t("error.requestFailed")
      }
    }
  }

  Process {
    id: discoverProc
    property string buf: ""
    stdout: SplitParser { onRead: function(line) { discoverProc.buf += line } }
    onExited: function() {
      root.discovering = false
      if (!discoverProc.buf) return
      try {
        var d = JSON.parse(discoverProc.buf)
        var list = (d && d.candidates) ? d.candidates : []
        root.discoveredHosts = list
        if (list.length > 0) root._showToast(strings.t("toast.discovered").arg(list.length), false)
        else root._showToast(strings.t("toast.noHosts"), false)
      } catch (e) {}
    }
  }

  // ==================== COMPACT / PILL BAR INDICATOR ====================
  WidgetButton {
    id: button
    bar: root.bar
    text: ""
    labelVisible: false
    hasVisualContent: true
    fixedWidth: root.vertical ? -1 : Math.ceil(barContent.implicitWidth + (root.showBarPill ? Style.spaceReal(12) : Style.spaceReal(9)))
    fixedHeight: root.vertical ? Math.ceil(barContent.implicitHeight + Style.spaceReal(7)) : -1
    tooltipText: Model.buildBarTooltip(root.effectiveConfigured, root.effectiveServer, root.effectiveSummary, {
      title: strings.t("plugin.name"),
      unconfigured: strings.t("tooltip.unconfigured"),
      healthy: strings.t("tooltip.healthy"),
      attention: strings.t("tooltip.attention"),
      hint: strings.t("tooltip.hint")
    })

    onPressed: function(mouseButton) {
      if (mouseButton === Qt.MiddleButton) {
        root.refreshSnapshot(true)
      } else if (mouseButton === Qt.RightButton) {
        if (root.popupOpen && root.activeTab === "alerts") root.close()
        else root.open("alerts")
      } else {
        if (root.popupOpen) root.close()
        else root.open("pools")
      }
    }

    Item {
      id: barContent
      anchors.centerIn: parent
      implicitWidth: root.showBarPill ? nasPill.implicitWidth : barIcon.width
      implicitHeight: root.showBarPill ? nasPill.implicitHeight : barIcon.height

      readonly property color stateCol: {
        if (root.barState === "critical") return Commons.Color.urgent
        if (root.barState === "warning") return Commons.Color.warning
        if (root.barState === "ok") return Commons.Color.accent
        return root.bar ? root.bar.barForeground : Commons.Color.foreground
      }

      NasLensIcon {
        id: barIcon
        visible: !root.showBarPill
        anchors.centerIn: parent
        width: Math.max(15, Math.round(Style.font.body + 2))
        height: width
        iconColor: barContent.stateCol
      }

      Rectangle {
        id: nasPill
        visible: root.showBarPill
        anchors.centerIn: parent
        radius: Math.min(Style.cornerRadius > 0 ? Style.cornerRadius : Style.space(4), Style.space(6))
        color: Qt.rgba(barContent.stateCol.r, barContent.stateCol.g, barContent.stateCol.b, 0.16)
        border.width: Style.spacing.hairline
        border.color: Qt.rgba(barContent.stateCol.r, barContent.stateCol.g, barContent.stateCol.b, 0.55)
        implicitWidth: pillRow.implicitWidth + Style.space(10)
        implicitHeight: Style.space(20)

        Row {
          id: pillRow
          anchors.centerIn: parent
          spacing: Style.space(4)

          NasLensIcon {
            width: Math.max(13, Math.round(Style.font.bodySmall + 2))
            height: width
            iconColor: barContent.stateCol
            anchors.verticalCenter: parent.verticalCenter
          }

          PlainText {
            text: {
              var s = root.effectiveSummary || {}
              if (Number(s.degradedPools) > 0) return strings.t("bar.degraded")
              var al = Number(s.alertCount) || 0
              if (al === 1) return strings.t("bar.alerts").arg(1)
              if (al > 1) return strings.t("bar.alertsPlural").arg(al)
              var pct = Number(s.totalCapacityBytes) > 0 ? (Number(s.totalUsagePct) || 0) : (Number(s.maxUsagePct) || 0)
              return strings.t("bar.pools").arg(pct)
            }
            color: root.bar ? root.bar.barForeground : Commons.Color.foreground
            font.family: root.bar ? root.bar.fontFamily : Style.font.family
            font.pixelSize: Math.max(10, Math.round(Style.font.bodySmall))
            font.bold: true
            anchors.verticalCenter: parent.verticalCenter
          }
        }
      }
    }
  }

  // ==================== 3-TAB KEYBOARD DASHBOARD PANEL ====================
  KeyboardPanel {
    id: popup
    anchorItem: root
    bar: root.bar
    owner: root
    open: root.popupOpen
    focusTarget: panel.defaultFocusTarget
    contentWidth: popup.fittedContentWidth(Style.space(556))
    contentHeight: popup.fittedContentHeight(panel.implicitHeight)

    NasPanelContent {
      id: panel
      width: parent.width
      open: root.popupOpen
      strings: strings
      activeTab: root.activeTab
      setupOpen: root.setupOpen
      barDisplayMode: root.barDisplayMode
      readOnlyMode: root.readOnlyMode
      configured: root.effectiveConfigured
      savedUrl: root.savedUrl
      hasSavedKey: root.hasSavedKey
      pastedApiKey: root.pastedApiKey
      warnUsagePct: root.warnUsagePct
      warnTempC: root.warnTempC
      nowEpochSec: root.effectiveNowEpoch
      serverInfo: root.effectiveServer
      poolsList: root.effectivePools
      disksList: root.effectiveDisks
      appsList: root.effectiveApps
      sharesList: root.effectiveShares
      alertsList: root.effectiveAlerts
      snapshotsList: root.effectiveSnapshots
      summaryInfo: root.effectiveSummary
      discoveredHosts: root.discoveredHosts
      untrustedCertInfo: root.untrustedCertInfo
      loadingSnapshot: root.loadingSnapshot
      savingConfig: root.savingConfig
      discovering: root.discovering
      runningAppAction: root.runningAppAction
      lastError: root.lastError
      toastText: root.toastText
      toastIsError: root.toastIsError

      onTabSelected: function(tab) { root.activeTab = tab; root.setupOpen = false }
      onSetupToggled: function() { root.setupOpen = !root.setupOpen }
      onBarDisplayChanged: function(mode) { root.setBarDisplay(mode) }
      onCloseRequested: root.close()
      onRefreshRequested: root.refreshSnapshot(true)
      onSaveConfigRequested: function(u, k) { root.saveConfig(u, k, "") }
      onPasteApiKeyRequested: root.pasteApiKey()
      onAppActionRequested: function(srvUrl, app, act) { root.runAppAction(srvUrl, app, act) }
      onTrustCertRequested: root.trustAndPinCert()
      onDisconnectRequested: root.disconnectServer()
      onDiscoverRequested: root.discoverLan()
      onOpenWebRequested: function(u) { root.openWebUrl(u) }
    }
  }
}
