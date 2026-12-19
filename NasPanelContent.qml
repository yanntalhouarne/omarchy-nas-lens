import QtQuick
import QtQuick.Layouts
import qs.Commons
import qs.Commons as Commons
import qs.Ui
import "NasModel.js" as Model

// 3-tab TrueNAS SCALE / CORE cockpit hosted inside KeyboardPanel:
//   1. Pools              — ZFS pool health, usage bars, scrub status, and drive thermal grid
//   2. Apps & Shares      — SCALE apps (status/version/portal) and active SMB/NFS shares
//   3. Snapshots & Alerts — Active system alerts and recent ZFS snapshots
// Plus inline Setup / LAN Discovery / TOFU TLS Certificate Pinning drawer.
Item {
  id: popup

  required property var strings
  property bool open: false
  property string activeTab: "pools"
  property bool setupOpen: false
  property string barDisplayMode: "icon"
  property bool readOnlyMode: false
  property bool configured: false
  property string savedUrl: ""
  property bool hasSavedKey: false
  property string pastedApiKey: ""
  property int warnUsagePct: 85
  property int warnTempC: 50
  property int nowEpochSec: 0

  property var serverInfo: ({ url: "", hostname: "", version: "", uptimeSec: 0, cores: 0, load1m: 0, loadPct: 0, physMemBytes: 0 })
  property var poolsList: []
  property var disksList: []
  property var appsList: []
  property var sharesList: []
  property var alertsList: []
  property var snapshotsList: []
  property var summaryInfo: ({ totalPools: 0, degradedPools: 0, maxUsagePct: 0, maxTempC: -1, runningApps: 0, totalApps: 0, totalShares: 0, alertCount: 0, criticalAlerts: 0, warningAlerts: 0 })
  property var discoveredHosts: []
  property var untrustedCertInfo: null

  property bool loadingSnapshot: false
  property bool savingConfig: false
  property bool discovering: false
  property bool runningAppAction: false
  property string lastError: ""
  property string toastText: ""
  property bool toastIsError: false

  property bool showKeyPlain: false
  property string armedAppKey: ""

  signal tabSelected(string tab)
  signal setupToggled()
  signal barDisplayChanged(string mode)
  signal closeRequested()
  signal refreshRequested()
  signal saveConfigRequested(string url, string apiKey)
  signal pasteApiKeyRequested()
  signal appActionRequested(string serverUrl, string appName, string action)
  signal trustCertRequested()
  signal disconnectRequested()
  signal discoverRequested()
  signal openWebRequested(string url)

  implicitWidth: Style.space(556)
  implicitHeight: mainCol.implicitHeight
  readonly property alias defaultFocusTarget: keySink

  readonly property color fg: Commons.Color.popups.text
  readonly property color muted: Commons.Color.muted
  readonly property color accent: Commons.Color.accent
  readonly property color warnCol: Commons.Color.warning
  readonly property color critCol: Commons.Color.urgent
  readonly property color okCol: "#34d399"
  readonly property color cardBg: Qt.rgba(fg.r, fg.g, fg.b, 0.04)
  readonly property color cardBorder: Qt.rgba(fg.r, fg.g, fg.b, 0.11)
  readonly property color inputBg: Qt.rgba(fg.r, fg.g, fg.b, 0.06)

  readonly property bool showSetupDrawer: setupOpen || !configured
  readonly property string displayedServerUrl: String((serverInfo && serverInfo.url) || "")
  readonly property string webUiUrl: displayedServerUrl || String(savedUrl || "")

  onSavedUrlChanged: {
    armedAppKey = ""
    if (savedUrl && !urlInput.text) urlInput.text = savedUrl
  }
  onServerInfoChanged: armedAppKey = ""
  onPastedApiKeyChanged: {
    if (pastedApiKey) keyInput.text = pastedApiKey
  }
  onAppsListChanged: armedAppKey = ""
  onActiveTabChanged: armedAppKey = ""
  onOpenChanged: if (!open) armedAppKey = ""

  function _handleAppAction(appName, currentState, action) {
    var srvUrl = displayedServerUrl
    var res = Model.resolveAppActionConfirm(armedAppKey, srvUrl, appName, currentState, action)
    armedAppKey = res.nextArmedKey
    if (res.execute) {
      popup.appActionRequested(srvUrl, appName, action)
    }
  }

  function _cardRadius() {
    var cr = Style.cornerRadius
    if (cr <= 0) return Style.space(4)
    return Math.min(cr, Style.space(8))
  }

  function _poolColor(pool) {
    if (!pool) return accent
    if (!pool.healthy || String(pool.status) !== "ONLINE") return critCol
    if (Number(pool.usedPct) >= warnUsagePct) return warnCol
    return accent
  }

  function _tempColor(tempC) {
    var t = Number(tempC)
    if (t < 0) return muted
    if (t >= warnTempC + 6) return critCol
    if (t >= warnTempC) return warnCol
    return okCol
  }

  function _alertColor(level) {
    var lv = String(level || "").toUpperCase()
    if (lv === "CRITICAL" || lv === "ALERT" || lv === "EMERGENCY" || lv === "ERROR") return critCol
    if (lv === "WARNING") return warnCol
    return accent
  }

  Item {
    id: keySink
    focus: popup.open && !urlInput.activeFocus && !keyInput.activeFocus
    Keys.onPressed: function(event) {
      if (event.key === Qt.Key_Escape) {
        if (popup.configured && popup.setupOpen) {
          popup.setupToggled()
        } else {
          popup.closeRequested()
        }
        event.accepted = true
      } else if (event.key === Qt.Key_1) {
        popup.tabSelected("pools"); event.accepted = true
      } else if (event.key === Qt.Key_2) {
        popup.tabSelected("services"); event.accepted = true
      } else if (event.key === Qt.Key_3) {
        popup.tabSelected("alerts"); event.accepted = true
      } else if (event.key === Qt.Key_R && !(event.modifiers & Qt.ControlModifier)) {
        popup.refreshRequested(); event.accepted = true
      }
    }
  }

  Column {
    id: mainCol
    width: parent.width
    spacing: Style.space(8)

    // ==================== HEADER ====================
    RowLayout {
      width: parent.width
      spacing: Style.space(6)

      NasLensIcon {
        Layout.preferredWidth: Style.space(18)
        Layout.preferredHeight: Style.space(18)
        iconColor: {
          var s = popup.summaryInfo || {}
          if (!popup.configured) return popup.fg
          if (Number(s.degradedPools) > 0 || Number(s.criticalAlerts) > 0) return popup.critCol
          if (Number(s.warningAlerts) > 0 || Number(s.maxUsagePct) >= popup.warnUsagePct) return popup.warnCol
          return popup.accent
        }
        Layout.alignment: Qt.AlignVCenter
      }

      Column {
        Layout.fillWidth: true
        Layout.minimumWidth: Style.space(90)
        spacing: 1
        PlainText {
          width: parent.width
          elide: Text.ElideRight
          text: strings.t("plugin.name")
          color: popup.fg
          font.family: Style.font.family
          font.pixelSize: Style.font.body
          font.bold: true
        }
        PlainText {
          width: parent.width
          elide: Text.ElideRight
          text: {
            if (!popup.configured) return strings.t("header.unconfigured")
            var host = (popup.serverInfo && popup.serverInfo.hostname) || "TrueNAS"
            var s = popup.summaryInfo || {}
            if (Number(s.alertCount) > 0) {
              return strings.t("header.alerts").arg(host).arg(Number(s.alertCount))
            }
            var pct = Number(s.totalCapacityBytes) > 0 ? (Number(s.totalUsagePct) || 0) : (Number(s.maxUsagePct) || 0)
            return strings.t("header.summary").arg(host).arg(Number(s.totalPools) || 0).arg(pct)
          }
          color: popup.muted
          font.family: Style.font.family
          font.pixelSize: Style.font.caption
        }
      }

      // 3-tab strip (stays visible while Settings is open so clicking any tab jumps straight back)
      Rectangle {
        visible: popup.configured
        radius: popup._cardRadius()
        color: popup.cardBg
        border.width: Style.spacing.hairline
        border.color: popup.cardBorder
        implicitWidth: tabRow.implicitWidth + Style.space(4)
        implicitHeight: Style.space(26)

        Row {
          id: tabRow
          anchors.centerIn: parent
          spacing: Style.space(2)

          Repeater {
            model: [
              { id: "pools", glyph: "󰋊", label: strings.t("tab.pools") },
              { id: "services", glyph: "󰒍", label: strings.t("tab.services") },
              { id: "alerts", glyph: "󰀨", label: strings.t("tab.alerts") }
            ]
            delegate: Rectangle {
              required property var modelData
              readonly property bool active: !popup.showSetupDrawer && popup.activeTab === modelData.id
              radius: Math.max(2, popup._cardRadius() - 2)
              color: active ? Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.22) : "transparent"
              implicitWidth: tabLblRow.implicitWidth + Style.space(9)
              implicitHeight: Style.space(22)

              Row {
                id: tabLblRow
                anchors.centerIn: parent
                spacing: Style.space(4)
                PlainText { text: modelData.glyph; color: active ? popup.accent : popup.muted; font.family: Style.font.family; font.pixelSize: Style.font.caption; anchors.verticalCenter: parent.verticalCenter }
                PlainText { text: modelData.label; color: active ? popup.fg : popup.muted; font.family: Style.font.family; font.pixelSize: Style.font.caption; font.bold: active; anchors.verticalCenter: parent.verticalCenter }
              }

              MouseArea {
                anchors.fill: parent
                cursorShape: Qt.PointingHandCursor
                onClicked: popup.tabSelected(modelData.id)
              }
            }
          }
        }
      }

      // Inline Icon / Pill toggle
      Rectangle {
        radius: Math.max(2, popup._cardRadius() - 2)
        color: popup.cardBg
        border.width: Style.spacing.hairline
        border.color: popup.cardBorder
        implicitWidth: bdTxt.implicitWidth + Style.space(9)
        implicitHeight: Style.space(24)
        PlainText {
          id: bdTxt
          anchors.centerIn: parent
          text: popup.barDisplayMode === "pill" ? strings.t("action.barPill") : strings.t("action.barIcon")
          color: popup.muted
          font.family: Style.font.family
          font.pixelSize: Math.max(9, Style.font.caption - 1)
          font.bold: true
        }
        MouseArea {
          anchors.fill: parent
          cursorShape: Qt.PointingHandCursor
          onClicked: popup.barDisplayChanged(popup.barDisplayMode === "pill" ? "icon" : "pill")
        }
      }

      // Open TrueNAS Web UI icon button (1-click access from the main header)
      Button {
        visible: popup.configured && Boolean(popup.webUiUrl)
        text: ""
        iconText: "󰏌"
        iconSize: Style.font.bodySmall
        bordered: true
        horizontalPadding: Style.space(6)
        verticalPadding: Style.space(3)
        tooltipText: Model.neutralizeMarkup(strings.t("action.openWebUi"))
        foreground: popup.accent
        accent: popup.accent
        onClicked: popup.openWebRequested(popup.webUiUrl)
      }

      // Setup / gear button
      Button {
        text: ""
        iconText: "󰒓"
        iconSize: Style.font.bodySmall
        bordered: true
        active: popup.showSetupDrawer
        horizontalPadding: Style.space(6)
        verticalPadding: Style.space(3)
        tooltipText: Model.neutralizeMarkup(popup.configured && popup.showSetupDrawer ? strings.t("action.back") : strings.t("action.setup"))
        foreground: popup.showSetupDrawer ? popup.accent : popup.muted
        accent: popup.accent
        onClicked: popup.setupToggled()
      }

      // Refresh button
      Button {
        visible: popup.configured
        text: ""
        iconText: "󰑐"
        iconSize: Style.font.bodySmall
        bordered: true
        horizontalPadding: Style.space(6)
        verticalPadding: Style.space(3)
        tooltipText: Model.neutralizeMarkup(strings.t("action.refresh"))
        foreground: popup.loadingSnapshot ? popup.accent : popup.muted
        accent: popup.accent
        onClicked: popup.refreshRequested()
      }
    }

    // ==================== TOAST / ERROR BANNER ====================
    Rectangle {
      visible: Boolean(popup.toastText || popup.lastError)
      width: parent.width
      implicitHeight: bannerTxt.implicitHeight + Style.space(10)
      radius: popup._cardRadius()
      color: (popup.toastIsError || (!popup.toastText && popup.lastError))
        ? Qt.rgba(popup.critCol.r, popup.critCol.g, popup.critCol.b, 0.14)
        : Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.14)
      border.width: Style.spacing.hairline
      border.color: (popup.toastIsError || (!popup.toastText && popup.lastError))
        ? Qt.rgba(popup.critCol.r, popup.critCol.g, popup.critCol.b, 0.45)
        : Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.45)

      PlainText {
        id: bannerTxt
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.verticalCenter: parent.verticalCenter
        anchors.margins: Style.space(8)
        wrapMode: Text.WordWrap
        text: popup.toastText || popup.lastError
        color: popup.fg
        font.family: Style.font.family
        font.pixelSize: Style.font.caption
      }
    }

    // ==================== INLINE SETUP & TOFU PIN DRAWER ====================
    Rectangle {
      visible: popup.showSetupDrawer
      width: parent.width
      implicitHeight: setupCol.implicitHeight + Style.space(18)
      radius: popup._cardRadius()
      color: popup.cardBg
      border.width: Style.spacing.hairline
      border.color: popup.cardBorder

      Column {
        id: setupCol
        anchors.left: parent.left
        anchors.right: parent.right
        anchors.top: parent.top
        anchors.margins: Style.space(9)
        spacing: Style.space(7)

        RowLayout {
          width: parent.width
          spacing: Style.space(6)
          Button {
            visible: popup.configured
            text: strings.t("action.back")
            iconText: Commons.I18n.rightToLeft ? "󰁔" : "󰁍"
            fontSize: Math.max(9, Style.font.caption - 1)
            iconSize: Math.max(10, Style.font.caption)
            bordered: true
            horizontalPadding: Style.space(7)
            verticalPadding: Style.space(2)
            foreground: popup.accent
            accent: popup.accent
            onClicked: popup.setupToggled()
          }
          PlainText {
            Layout.fillWidth: true
            elide: Text.ElideRight
            text: strings.t("setup.title")
            color: popup.fg
            font.family: Style.font.family
            font.pixelSize: Style.font.caption
            font.bold: true
          }
          Button {
            text: strings.t("action.discover")
            fontSize: Math.max(9, Style.font.caption - 1)
            bordered: true
            horizontalPadding: Style.space(7)
            verticalPadding: Style.space(2)
            foreground: popup.discovering ? popup.accent : popup.muted
            accent: popup.accent
            onClicked: popup.discoverRequested()
          }
        }

        // Discovered LAN candidates
        Column {
          visible: Model.toArray(popup.discoveredHosts).length > 0
          width: parent.width
          spacing: Style.space(4)
          PlainText {
            text: strings.t("setup.discovered")
            color: popup.muted
            font.family: Style.font.family
            font.pixelSize: Math.max(8, Style.font.caption - 1)
          }
          Flow {
            width: parent.width
            spacing: Style.space(5)
            Repeater {
              model: Model.toArray(popup.discoveredHosts)
              delegate: Rectangle {
                required property var modelData
                implicitWidth: dcTxt.implicitWidth + Style.space(12)
                implicitHeight: Style.space(22)
                radius: Style.space(4)
                color: Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.14)
                border.width: Style.spacing.hairline
                border.color: Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.45)
                PlainText {
                  id: dcTxt
                  anchors.centerIn: parent
                  text: modelData.label || modelData.url
                  color: popup.accent
                  font.family: Style.font.family
                  font.pixelSize: Math.max(9, Style.font.caption - 1)
                  font.bold: true
                }
                MouseArea {
                  anchors.fill: parent
                  cursorShape: Qt.PointingHandCursor
                  onClicked: urlInput.text = modelData.url
                }
              }
            }
          }
        }

        // URL field
        Column {
          width: parent.width
          spacing: Style.space(3)
          PlainText { text: strings.t("setup.urlLabel"); color: popup.muted; font.family: Style.font.family; font.pixelSize: Math.max(9, Style.font.caption - 1) }
          Rectangle {
            width: parent.width
            height: Style.space(28)
            radius: Math.max(2, popup._cardRadius() - 2)
            color: popup.inputBg
            border.width: Style.spacing.hairline
            border.color: urlInput.activeFocus ? popup.accent : popup.cardBorder
            TextInput {
              id: urlInput
              anchors.fill: parent
              anchors.leftMargin: Style.space(8)
              anchors.rightMargin: Style.space(8)
              verticalAlignment: TextInput.AlignVCenter
              color: popup.fg
              selectionColor: popup.accent
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
              clip: true
              text: popup.savedUrl
              PlainText {
                visible: !urlInput.text
                anchors.verticalCenter: parent.verticalCenter
                text: strings.t("setup.urlPlaceholder")
                color: popup.muted
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
              }
            }
          }
        }

        // API Key field (native Qt paste routed through bounded Python helper)
        Column {
          width: parent.width
          spacing: Style.space(3)
          PlainText { text: strings.t("setup.keyLabel"); color: popup.muted; font.family: Style.font.family; font.pixelSize: Math.max(9, Style.font.caption - 1) }
          RowLayout {
            width: parent.width
            spacing: Style.space(6)
            Rectangle {
              Layout.fillWidth: true
              height: Style.space(28)
              radius: Math.max(2, popup._cardRadius() - 2)
              color: popup.inputBg
              border.width: Style.spacing.hairline
              border.color: keyInput.activeFocus ? popup.accent : popup.cardBorder
              RowLayout {
                anchors.fill: parent
                anchors.leftMargin: Style.space(8)
                anchors.rightMargin: Style.space(6)
                spacing: Style.space(6)
                TextInput {
                  id: keyInput
                  Layout.fillWidth: true
                  color: popup.fg
                  selectionColor: popup.accent
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  echoMode: popup.showKeyPlain ? TextInput.Normal : TextInput.Password
                  maximumLength: 512
                  clip: true
                  Keys.onShortcutOverride: function(event) {
                    if (event.matches(StandardKey.Paste)
                        || (event.key === Qt.Key_V && (event.modifiers & Qt.ControlModifier))
                        || (event.key === Qt.Key_Insert && (event.modifiers & Qt.ShiftModifier))) {
                      event.accepted = true
                    }
                  }
                  Keys.onPressed: function(event) {
                    if (event.matches(StandardKey.Paste)
                        || (event.key === Qt.Key_V && (event.modifiers & Qt.ControlModifier))
                        || (event.key === Qt.Key_Insert && (event.modifiers & Qt.ShiftModifier))) {
                      event.accepted = true
                      popup.pasteApiKeyRequested()
                    }
                  }
                  MouseArea {
                    anchors.fill: parent
                    acceptedButtons: Qt.MiddleButton | Qt.RightButton
                    onPressed: function(mouse) {
                      mouse.accepted = true
                      if (mouse.button === Qt.MiddleButton) popup.pasteApiKeyRequested()
                    }
                  }
                  PlainText {
                    visible: !keyInput.text
                    anchors.verticalCenter: parent.verticalCenter
                    text: strings.t("setup.keyPlaceholder")
                    color: popup.muted
                    font.family: Style.font.family
                    font.pixelSize: Style.font.caption
                  }
                }
                PlainText {
                  text: popup.showKeyPlain ? "󰈉" : "󰈈"
                  color: popup.muted
                  font.family: Style.font.family
                  font.pixelSize: Style.font.bodySmall
                  MouseArea {
                    anchors.fill: parent
                    cursorShape: Qt.PointingHandCursor
                    onClicked: popup.showKeyPlain = !popup.showKeyPlain
                  }
                }
              }
            }
            Button {
              text: strings.t("action.paste")
              fontSize: Math.max(9, Style.font.caption - 1)
              bordered: true
              horizontalPadding: Style.space(8)
              verticalPadding: Style.space(3)
              foreground: popup.accent
              accent: popup.accent
              onClicked: popup.pasteApiKeyRequested()
            }
          }
        }

        PlainText {
          width: parent.width
          wrapMode: Text.WordWrap
          text: strings.t("setup.steps")
          color: popup.muted
          font.family: Style.font.family
          font.pixelSize: Math.max(9, Style.font.caption - 1)
        }

        // TOFU TLS certificate verification card
        Rectangle {
          visible: Boolean(popup.untrustedCertInfo)
          width: parent.width
          implicitHeight: tlsCol.implicitHeight + Style.space(14)
          radius: Math.max(2, popup._cardRadius() - 2)
          color: Qt.rgba(popup.warnCol.r, popup.warnCol.g, popup.warnCol.b, 0.12)
          border.width: Style.spacing.hairline
          border.color: Qt.rgba(popup.warnCol.r, popup.warnCol.g, popup.warnCol.b, 0.55)

          Column {
            id: tlsCol
            anchors.left: parent.left
            anchors.right: parent.right
            anchors.top: parent.top
            anchors.margins: Style.space(7)
            spacing: Style.space(4)

            PlainText {
              text: strings.t("setup.tlsTitle")
              color: popup.warnCol
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
              font.bold: true
            }
            PlainText {
              width: parent.width
              wrapMode: Text.WordWrap
              text: strings.t("setup.tlsBody").arg((popup.untrustedCertInfo && popup.untrustedCertInfo.host) || "")
              color: popup.fg
              font.family: Style.font.family
              font.pixelSize: Math.max(9, Style.font.caption - 1)
            }
            PlainText {
              width: parent.width
              wrapMode: Text.WrapAnywhere
              text: "SHA-256: " + ((popup.untrustedCertInfo && popup.untrustedCertInfo.fingerprint) || "")
              color: popup.accent
              font.family: Style.font.family
              font.pixelSize: Math.max(8, Style.font.caption - 2)
              font.bold: true
            }
            Button {
              text: strings.t("action.trustPin")
              fontSize: Math.max(9, Style.font.caption - 1)
              bordered: true
              horizontalPadding: Style.space(9)
              verticalPadding: Style.space(3)
              foreground: popup.warnCol
              accent: popup.warnCol
              onClicked: popup.trustCertRequested()
            }
          }
        }

        // Action row
        RowLayout {
          width: parent.width
          spacing: Style.space(6)
          Button {
            text: strings.t("action.save")
            fontSize: Style.font.caption
            bordered: true
            horizontalPadding: Style.space(10)
            verticalPadding: Style.space(3)
            foreground: popup.accent
            accent: popup.accent
            enabled: !popup.savingConfig && Boolean(urlInput.text.trim())
            onClicked: popup.saveConfigRequested(urlInput.text, keyInput.text)
          }
          Button {
            visible: popup.configured
            text: strings.t("action.cancel")
            fontSize: Style.font.caption
            bordered: true
            horizontalPadding: Style.space(8)
            verticalPadding: Style.space(3)
            foreground: popup.muted
            accent: popup.accent
            onClicked: popup.setupToggled()
          }
          Item { Layout.fillWidth: true }
          Button {
            visible: popup.configured && Boolean(popup.webUiUrl)
            text: strings.t("action.webUi")
            iconText: "󰏌"
            fontSize: Style.font.caption
            iconSize: Style.font.caption
            bordered: true
            horizontalPadding: Style.space(8)
            verticalPadding: Style.space(3)
            foreground: popup.fg
            accent: popup.accent
            onClicked: popup.openWebRequested(popup.webUiUrl)
          }
          Button {
            visible: popup.configured
            text: strings.t("action.disconnect")
            fontSize: Style.font.caption
            bordered: true
            horizontalPadding: Style.space(8)
            verticalPadding: Style.space(3)
            foreground: popup.critCol
            accent: popup.critCol
            onClicked: popup.disconnectRequested()
          }
        }
      }
    }

    // ==================== TAB 1: POOLS & DISKS ====================
    Column {
      visible: !popup.showSetupDrawer && popup.activeTab === "pools"
      width: parent.width
      spacing: Style.space(7)

      // v1.1.0 Live System Vitals Strip (CPU Load / RAM / Uptime)
      RowLayout {
        visible: Boolean(popup.serverInfo && (Number(popup.serverInfo.cores) > 0 || Number(popup.serverInfo.physMemBytes) > 0 || Number(popup.serverInfo.uptimeSec) > 0))
        width: parent.width
        spacing: Style.space(6)

        Repeater {
          model: [
            {
              label: strings.t("vitals.cpuLoad"),
              val: (popup.serverInfo && Number(popup.serverInfo.cores) > 0)
                ? (String(popup.serverInfo.load1m || 0) + " (" + String(popup.serverInfo.loadPct || 0) + "%)")
                : "—",
              col: (popup.serverInfo && Number(popup.serverInfo.loadPct) >= 85) ? popup.warnCol : popup.accent
            },
            {
              label: strings.t("vitals.ram"),
              val: (popup.serverInfo && Number(popup.serverInfo.physMemBytes) > 0)
                ? Model.formatBytes(popup.serverInfo.physMemBytes)
                : "—",
              col: popup.fg
            },
            {
              label: strings.t("vitals.uptime"),
              val: (popup.serverInfo && Number(popup.serverInfo.uptimeSec) > 0)
                ? Model.formatUptime(popup.serverInfo.uptimeSec)
                : "—",
              col: popup.okCol
            }
          ]
          delegate: Rectangle {
            required property var modelData
            Layout.fillWidth: true
            Layout.preferredWidth: 1
            implicitHeight: Style.space(38)
            radius: Math.max(2, popup._cardRadius() - 2)
            color: popup.cardBg
            border.width: Style.spacing.hairline
            border.color: popup.cardBorder
            Column {
              anchors.centerIn: parent
              spacing: 1
              PlainText { anchors.horizontalCenter: parent.horizontalCenter; text: modelData.val; color: modelData.col; font.family: Style.font.family; font.pixelSize: Style.font.caption; font.bold: true }
              PlainText { anchors.horizontalCenter: parent.horizontalCenter; text: modelData.label; color: popup.muted; font.family: Style.font.family; font.pixelSize: Math.max(8, Style.font.caption - 2) }
            }
          }
        }
      }

      // Whole TrueNAS Total Storage Capacity Bar
      Rectangle {
        id: totStoreCard
        visible: Boolean(popup.summaryInfo && Number(popup.summaryInfo.totalCapacityBytes) > 0)
        readonly property int totPct: Math.max(0, Math.min(100, Number(popup.summaryInfo && popup.summaryInfo.totalUsagePct) || 0))
        readonly property color totCol: totPct >= popup.warnUsagePct ? popup.warnCol : popup.accent
        width: parent.width
        implicitHeight: totStoreCol.implicitHeight + Style.space(12)
        radius: Math.max(2, popup._cardRadius() - 2)
        color: Qt.rgba(totCol.r, totCol.g, totCol.b, 0.08)
        border.width: Style.spacing.hairline
        border.color: Qt.rgba(totCol.r, totCol.g, totCol.b, 0.32)

        Column {
          id: totStoreCol
          anchors.left: parent.left
          anchors.right: parent.right
          anchors.verticalCenter: parent.verticalCenter
          anchors.margins: Style.space(8)
          spacing: Style.space(4)

          RowLayout {
            width: parent.width
            spacing: Style.space(6)
            PlainText {
              text: "󰋊"
              color: totStoreCard.totCol
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
            }
            PlainText {
              text: strings.t("pools.totalStorage")
              color: popup.fg
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
              font.bold: true
            }
            Item { Layout.fillWidth: true }
            PlainText {
              text: Model.formatBytes(popup.summaryInfo ? popup.summaryInfo.totalUsedBytes : 0) + " / " + Model.formatBytes(popup.summaryInfo ? popup.summaryInfo.totalCapacityBytes : 0)
              color: popup.muted
              font.family: Style.font.family
              font.pixelSize: Math.max(9, Style.font.caption - 1)
            }
            PlainText {
              text: String(totStoreCard.totPct) + "%"
              color: totStoreCard.totCol
              font.family: Style.font.family
              font.pixelSize: Style.font.caption
              font.bold: true
            }
          }

          Rectangle {
            width: parent.width
            height: Style.space(5)
            radius: height / 2
            color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.10)
            Rectangle {
              width: totStoreCard.totPct > 0 ? Math.max(height, parent.width * totStoreCard.totPct / 100) : 0
              height: parent.height
              radius: height / 2
              color: totStoreCard.totCol
            }
          }
        }
      }

      RowLayout {
        width: parent.width
        PlainText {
          Layout.fillWidth: true
          text: strings.t("pools.sectionPools")
          color: popup.muted
          font.family: Style.font.family
          font.pixelSize: Math.max(9, Style.font.caption - 1)
          font.bold: true
        }
        Button {
          visible: Boolean(popup.webUiUrl)
          text: strings.t("action.webUi")
          iconText: "󰏌"
          fontSize: Math.max(9, Style.font.caption - 1)
          iconSize: Math.max(10, Style.font.caption)
          bordered: true
          horizontalPadding: Style.space(8)
          verticalPadding: Style.space(2)
          tooltipText: Model.neutralizeMarkup(strings.t("action.openWebUi"))
          foreground: popup.accent
          accent: popup.accent
          onClicked: popup.openWebRequested(popup.webUiUrl)
        }
      }

      Rectangle {
        visible: Model.toArray(popup.poolsList).length === 0
        width: parent.width
        implicitHeight: Style.space(48)
        radius: popup._cardRadius()
        color: popup.cardBg
        border.width: Style.spacing.hairline
        border.color: popup.cardBorder
        PlainText {
          anchors.centerIn: parent
          text: strings.t("pools.empty")
          color: popup.muted
          font.family: Style.font.family
          font.pixelSize: Style.font.caption
        }
      }

      Column {
        width: parent.width
        spacing: Style.space(5)
        Repeater {
          model: Model.toArray(popup.poolsList).slice(0, 6)
          delegate: Rectangle {
            id: pCard
            required property var modelData
            readonly property color barCol: popup._poolColor(modelData)
            width: parent.width
            implicitHeight: pCol.implicitHeight + Style.space(14)
            radius: Math.max(2, popup._cardRadius() - 2)
            color: popup.cardBg
            border.width: Style.spacing.hairline
            border.color: (!modelData.healthy || String(modelData.status) !== "ONLINE")
              ? Qt.rgba(popup.critCol.r, popup.critCol.g, popup.critCol.b, 0.50)
              : popup.cardBorder

            Column {
              id: pCol
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              anchors.margins: Style.space(8)
              spacing: Style.space(5)

              RowLayout {
                width: parent.width
                spacing: Style.space(6)
                PlainText {
                  text: pCard.modelData.name
                  color: popup.fg
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  font.bold: true
                }
                Rectangle {
                  radius: Style.space(3)
                  color: Qt.rgba(pCard.barCol.r, pCard.barCol.g, pCard.barCol.b, 0.16)
                  border.width: Style.spacing.hairline
                  border.color: Qt.rgba(pCard.barCol.r, pCard.barCol.g, pCard.barCol.b, 0.48)
                  implicitWidth: stTxt.implicitWidth + Style.space(8)
                  implicitHeight: Style.space(16)
                  PlainText {
                    id: stTxt
                    anchors.centerIn: parent
                    text: pCard.modelData.status
                    color: pCard.barCol
                    font.family: Style.font.family
                    font.pixelSize: Math.max(8, Style.font.caption - 2)
                    font.bold: true
                  }
                }
                PlainText {
                  visible: Number(pCard.modelData.diskCount) > 0
                  text: strings.t("pools.disksCount").arg(pCard.modelData.diskCount)
                  color: popup.muted
                  font.family: Style.font.family
                  font.pixelSize: Math.max(8, Style.font.caption - 2)
                }
                Item { Layout.fillWidth: true }
                PlainText {
                  text: Model.formatBytes(pCard.modelData.usedBytes) + " / " + Model.formatBytes(pCard.modelData.totalBytes)
                  color: popup.muted
                  font.family: Style.font.family
                  font.pixelSize: Math.max(9, Style.font.caption - 1)
                }
                PlainText {
                  text: String(Number(pCard.modelData.usedPct) || 0) + "%"
                  color: pCard.barCol
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  font.bold: true
                }
              }

              // Usage progress bar
              Rectangle {
                width: parent.width
                height: Style.space(6)
                radius: height / 2
                color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.09)
                Rectangle {
                  width: Math.max(height, parent.width * Math.max(0, Math.min(100, Number(pCard.modelData.usedPct) || 0)) / 100)
                  height: parent.height
                  radius: height / 2
                  color: pCard.barCol
                }
              }
            }
          }
        }
      }

      // Drive Thermals Grid
      PlainText {
        visible: Model.toArray(popup.disksList).length > 0
        text: strings.t("pools.sectionDisks")
        color: popup.muted
        font.family: Style.font.family
        font.pixelSize: Math.max(9, Style.font.caption - 1)
        font.bold: true
      }

      GridLayout {
        visible: Model.toArray(popup.disksList).length > 0
        width: parent.width
        columns: 2
        columnSpacing: Style.space(6)
        rowSpacing: Style.space(5)

        Repeater {
          model: Model.toArray(popup.disksList).slice(0, 8)
          delegate: Rectangle {
            id: dTile
            required property var modelData
            readonly property color tCol: popup._tempColor(modelData.tempC)
            Layout.fillWidth: true
            Layout.preferredWidth: 1
            implicitHeight: Style.space(38)
            radius: Math.max(2, popup._cardRadius() - 2)
            color: popup.cardBg
            border.width: Style.spacing.hairline
            border.color: popup.cardBorder

            RowLayout {
              anchors.fill: parent
              anchors.leftMargin: Style.space(8)
              anchors.rightMargin: Style.space(8)
              spacing: Style.space(6)

              Column {
                Layout.fillWidth: true
                spacing: 0
                Row {
                  spacing: Style.space(5)
                  PlainText { text: dTile.modelData.name; color: popup.fg; font.family: Style.font.family; font.pixelSize: Style.font.caption; font.bold: true }
                  PlainText { visible: Boolean(dTile.modelData.pool); text: dTile.modelData.pool; color: popup.accent; font.family: Style.font.family; font.pixelSize: Math.max(8, Style.font.caption - 2) }
                }
                PlainText {
                  width: parent.width
                  elide: Text.ElideRight
                  text: (dTile.modelData.model || dTile.modelData.type || "") + (Number(dTile.modelData.sizeBytes) > 0 ? " · " + Model.formatBytes(dTile.modelData.sizeBytes) : "")
                  color: popup.muted
                  font.family: Style.font.family
                  font.pixelSize: Math.max(8, Style.font.caption - 2)
                }
              }

              Rectangle {
                visible: Number(dTile.modelData.tempC) >= 0
                radius: Style.space(3)
                color: Qt.rgba(dTile.tCol.r, dTile.tCol.g, dTile.tCol.b, 0.16)
                border.width: Style.spacing.hairline
                border.color: Qt.rgba(dTile.tCol.r, dTile.tCol.g, dTile.tCol.b, 0.45)
                implicitWidth: tmpTxt.implicitWidth + Style.space(8)
                implicitHeight: Style.space(18)
                PlainText {
                  id: tmpTxt
                  anchors.centerIn: parent
                  text: String(dTile.modelData.tempC) + "°C"
                  color: dTile.tCol
                  font.family: Style.font.family
                  font.pixelSize: Math.max(9, Style.font.caption - 1)
                  font.bold: true
                }
              }
            }
          }
        }
      }
    }

    // ==================== TAB 2: APPS & SHARES ====================
    Column {
      visible: !popup.showSetupDrawer && popup.activeTab === "services"
      width: parent.width
      spacing: Style.space(7)

      PlainText {
        text: strings.t("services.sectionApps")
        color: popup.muted
        font.family: Style.font.family
        font.pixelSize: Math.max(9, Style.font.caption - 1)
        font.bold: true
      }

      Rectangle {
        visible: Model.toArray(popup.appsList).length === 0
        width: parent.width
        implicitHeight: Style.space(42)
        radius: popup._cardRadius()
        color: popup.cardBg
        border.width: Style.spacing.hairline
        border.color: popup.cardBorder
        PlainText {
          anchors.centerIn: parent
          text: strings.t("services.appsEmpty")
          color: popup.muted
          font.family: Style.font.family
          font.pixelSize: Style.font.caption
        }
      }

      Column {
        visible: Model.toArray(popup.appsList).length > 0
        width: parent.width
        spacing: Style.space(4)
        Repeater {
          model: Model.toArray(popup.appsList).slice(0, 6)
          delegate: Rectangle {
            id: aRow
            required property var modelData
            readonly property bool running: modelData.state === "RUNNING" || modelData.state === "ACTIVE"
            width: parent.width
            height: Style.space(34)
            radius: Math.max(2, popup._cardRadius() - 2)
            color: popup.cardBg
            border.width: Style.spacing.hairline
            border.color: popup.cardBorder

            RowLayout {
              anchors.fill: parent
              anchors.leftMargin: Style.space(8)
              anchors.rightMargin: Style.space(8)
              spacing: Style.space(7)

              Rectangle {
                width: Style.space(7)
                height: Style.space(7)
                radius: height / 2
                color: aRow.running ? popup.okCol : popup.muted
              }
              PlainText {
                text: aRow.modelData.name
                color: popup.fg
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
                font.bold: true
              }
              PlainText {
                visible: Boolean(aRow.modelData.version)
                text: aRow.modelData.version
                color: popup.muted
                font.family: Style.font.family
                font.pixelSize: Math.max(8, Style.font.caption - 2)
              }
              Rectangle {
                visible: Boolean(aRow.modelData.upgradeAvailable)
                radius: Style.space(3)
                color: Qt.rgba(popup.warnCol.r, popup.warnCol.g, popup.warnCol.b, 0.18)
                implicitWidth: upgTxt.implicitWidth + Style.space(6)
                implicitHeight: Style.space(15)
                PlainText { id: upgTxt; anchors.centerIn: parent; text: "update"; color: popup.warnCol; font.family: Style.font.family; font.pixelSize: Math.max(8, Style.font.caption - 2); font.bold: true }
              }
              Item { Layout.fillWidth: true }
              PlainText {
                text: aRow.modelData.state
                color: aRow.running ? popup.okCol : popup.muted
                font.family: Style.font.family
                font.pixelSize: Math.max(8, Style.font.caption - 2)
                font.bold: true
              }
              // Action-bound 2-click SCALE App Start/Stop/Restart controls
              Button {
                visible: !popup.readOnlyMode && !aRow.running
                readonly property bool armed: popup.armedAppKey === Model.appConfirmKey(popup.displayedServerUrl, aRow.modelData.name, "start")
                text: armed ? strings.t("action.confirmStart") : strings.t("action.start")
                fontSize: Math.max(8, Style.font.caption - 2)
                bordered: true
                horizontalPadding: Style.space(6)
                verticalPadding: Style.space(1)
                foreground: armed ? popup.okCol : popup.fg
                accent: popup.okCol
                enabled: !popup.runningAppAction
                onClicked: popup._handleAppAction(aRow.modelData.name, aRow.modelData.state, "start")
              }
              Button {
                visible: !popup.readOnlyMode && aRow.running
                readonly property bool armed: popup.armedAppKey === Model.appConfirmKey(popup.displayedServerUrl, aRow.modelData.name, "redeploy")
                text: armed ? strings.t("action.confirmRestart") : strings.t("action.restart")
                fontSize: Math.max(8, Style.font.caption - 2)
                bordered: true
                horizontalPadding: Style.space(6)
                verticalPadding: Style.space(1)
                foreground: armed ? popup.warnCol : popup.muted
                accent: popup.warnCol
                enabled: !popup.runningAppAction
                onClicked: popup._handleAppAction(aRow.modelData.name, aRow.modelData.state, "redeploy")
              }
              Button {
                visible: !popup.readOnlyMode && aRow.running
                readonly property bool armed: popup.armedAppKey === Model.appConfirmKey(popup.displayedServerUrl, aRow.modelData.name, "stop")
                text: armed ? strings.t("action.confirmStop") : strings.t("action.stop")
                fontSize: Math.max(8, Style.font.caption - 2)
                bordered: true
                horizontalPadding: Style.space(6)
                verticalPadding: Style.space(1)
                foreground: armed ? popup.critCol : popup.muted
                accent: popup.critCol
                enabled: !popup.runningAppAction
                onClicked: popup._handleAppAction(aRow.modelData.name, aRow.modelData.state, "stop")
              }
              Button {
                visible: Boolean(aRow.modelData.portalUrl)
                text: strings.t("services.openApp")
                fontSize: Math.max(9, Style.font.caption - 1)
                bordered: true
                horizontalPadding: Style.space(6)
                verticalPadding: Style.space(1)
                foreground: popup.accent
                accent: popup.accent
                onClicked: popup.openWebRequested(aRow.modelData.portalUrl)
              }
            }
          }
        }
      }

      PlainText {
        text: strings.t("services.sectionShares")
        color: popup.muted
        font.family: Style.font.family
        font.pixelSize: Math.max(9, Style.font.caption - 1)
        font.bold: true
      }

      Rectangle {
        visible: Model.toArray(popup.sharesList).length === 0
        width: parent.width
        implicitHeight: Style.space(42)
        radius: popup._cardRadius()
        color: popup.cardBg
        border.width: Style.spacing.hairline
        border.color: popup.cardBorder
        PlainText {
          anchors.centerIn: parent
          text: strings.t("services.sharesEmpty")
          color: popup.muted
          font.family: Style.font.family
          font.pixelSize: Style.font.caption
        }
      }

      Column {
        visible: Model.toArray(popup.sharesList).length > 0
        width: parent.width
        spacing: Style.space(4)
        Repeater {
          model: Model.toArray(popup.sharesList).slice(0, 8)
          delegate: Rectangle {
            id: shRow
            required property var modelData
            readonly property bool hasUsage: Number(modelData.usedPct) >= 0 && Number(modelData.totalBytes) > 0
            readonly property int shPct: hasUsage ? Math.max(0, Math.min(100, Number(modelData.usedPct) || 0)) : 0
            readonly property color shCol: shPct >= popup.warnUsagePct ? popup.warnCol : popup.accent
            width: parent.width
            height: hasUsage ? Style.space(44) : Style.space(32)
            radius: Math.max(2, popup._cardRadius() - 2)
            color: popup.cardBg
            border.width: Style.spacing.hairline
            border.color: popup.cardBorder

            ColumnLayout {
              anchors.fill: parent
              anchors.leftMargin: Style.space(8)
              anchors.rightMargin: Style.space(8)
              anchors.topMargin: Style.space(5)
              anchors.bottomMargin: Style.space(5)
              spacing: Style.space(4)

              RowLayout {
                Layout.fillWidth: true
                spacing: Style.space(7)

                Rectangle {
                  radius: Style.space(3)
                  color: Qt.rgba(popup.accent.r, popup.accent.g, popup.accent.b, 0.16)
                  implicitWidth: protoTxt.implicitWidth + Style.space(8)
                  implicitHeight: Style.space(16)
                  PlainText {
                    id: protoTxt
                    anchors.centerIn: parent
                    text: shRow.modelData.protocol
                    color: popup.accent
                    font.family: Style.font.family
                    font.pixelSize: Math.max(8, Style.font.caption - 2)
                    font.bold: true
                  }
                }
                PlainText {
                  Layout.maximumWidth: Style.space(130)
                  elide: Text.ElideRight
                  text: shRow.modelData.name
                  color: popup.fg
                  font.family: Style.font.family
                  font.pixelSize: Style.font.caption
                  font.bold: true
                }
                PlainText {
                  Layout.fillWidth: true
                  elide: Text.ElideRight
                  text: shRow.modelData.path
                  color: popup.muted
                  font.family: Style.font.family
                  font.pixelSize: Math.max(8, Style.font.caption - 2)
                }
                PlainText {
                  visible: shRow.hasUsage
                  text: Model.formatBytes(shRow.modelData.usedBytes) + " / " + Model.formatBytes(shRow.modelData.totalBytes)
                  color: popup.muted
                  font.family: Style.font.family
                  font.pixelSize: Math.max(8, Style.font.caption - 2)
                }
                PlainText {
                  visible: shRow.hasUsage
                  text: String(shRow.shPct) + "%"
                  color: shRow.shCol
                  font.family: Style.font.family
                  font.pixelSize: Math.max(9, Style.font.caption - 1)
                  font.bold: true
                }
                Rectangle {
                  width: Style.space(6)
                  height: Style.space(6)
                  radius: height / 2
                  color: shRow.modelData.enabled ? popup.okCol : popup.muted
                }
              }

              Rectangle {
                visible: shRow.hasUsage
                Layout.fillWidth: true
                height: Style.space(4)
                radius: height / 2
                color: Qt.rgba(popup.fg.r, popup.fg.g, popup.fg.b, 0.09)
                Rectangle {
                  width: shRow.shPct > 0 ? Math.max(height, parent.width * shRow.shPct / 100) : 0
                  height: parent.height
                  radius: height / 2
                  color: shRow.shCol
                }
              }
            }
          }
        }
      }
    }

    // ==================== TAB 3: SNAPSHOTS & ALERTS ====================
    Column {
      visible: !popup.showSetupDrawer && popup.activeTab === "alerts"
      width: parent.width
      spacing: Style.space(7)

      PlainText {
        text: strings.t("alerts.sectionAlerts")
        color: popup.muted
        font.family: Style.font.family
        font.pixelSize: Math.max(9, Style.font.caption - 1)
        font.bold: true
      }

      Rectangle {
        visible: Model.toArray(popup.alertsList).length === 0
        width: parent.width
        implicitHeight: Style.space(40)
        radius: popup._cardRadius()
        color: Qt.rgba(popup.okCol.r, popup.okCol.g, popup.okCol.b, 0.08)
        border.width: Style.spacing.hairline
        border.color: Qt.rgba(popup.okCol.r, popup.okCol.g, popup.okCol.b, 0.35)
        PlainText {
          anchors.centerIn: parent
          text: strings.t("alerts.none")
          color: popup.okCol
          font.family: Style.font.family
          font.pixelSize: Style.font.caption
        }
      }

      Column {
        visible: Model.toArray(popup.alertsList).length > 0
        width: parent.width
        spacing: Style.space(4)
        Repeater {
          model: Model.toArray(popup.alertsList).slice(0, 5)
          delegate: Rectangle {
            id: alCard
            required property var modelData
            readonly property color col: popup._alertColor(modelData.level)
            width: parent.width
            implicitHeight: alRow.implicitHeight + Style.space(12)
            radius: Math.max(2, popup._cardRadius() - 2)
            color: Qt.rgba(col.r, col.g, col.b, 0.09)
            border.width: Style.spacing.hairline
            border.color: Qt.rgba(col.r, col.g, col.b, 0.42)

            RowLayout {
              id: alRow
              anchors.left: parent.left
              anchors.right: parent.right
              anchors.verticalCenter: parent.verticalCenter
              anchors.margins: Style.space(7)
              spacing: Style.space(7)

              Rectangle {
                radius: Style.space(3)
                color: Qt.rgba(alCard.col.r, alCard.col.g, alCard.col.b, 0.22)
                implicitWidth: lvTxt.implicitWidth + Style.space(8)
                implicitHeight: Style.space(16)
                PlainText { id: lvTxt; anchors.centerIn: parent; text: alCard.modelData.level; color: alCard.col; font.family: Style.font.family; font.pixelSize: Math.max(8, Style.font.caption - 2); font.bold: true }
              }
              PlainText {
                Layout.fillWidth: true
                wrapMode: Text.WordWrap
                text: alCard.modelData.message
                color: popup.fg
                font.family: Style.font.family
                font.pixelSize: Style.font.caption
              }
              PlainText {
                visible: Number(alCard.modelData.epoch) > 0
                text: Model.formatAge(alCard.modelData.epoch, popup.nowEpochSec)
                color: popup.muted
                font.family: Style.font.family
                font.pixelSize: Math.max(8, Style.font.caption - 2)
              }
            }
          }
        }
      }

      PlainText {
        text: strings.t("alerts.sectionSnapshots")
        color: popup.muted
        font.family: Style.font.family
        font.pixelSize: Math.max(9, Style.font.caption - 1)
        font.bold: true
      }

      Rectangle {
        visible: Model.toArray(popup.snapshotsList).length === 0
        width: parent.width
        implicitHeight: Style.space(40)
        radius: popup._cardRadius()
        color: popup.cardBg
        border.width: Style.spacing.hairline
        border.color: popup.cardBorder
        PlainText {
          anchors.centerIn: parent
          text: strings.t("alerts.snapsEmpty")
          color: popup.muted
          font.family: Style.font.family
          font.pixelSize: Style.font.caption
        }
      }

      Column {
        visible: Model.toArray(popup.snapshotsList).length > 0
        width: parent.width
        spacing: Style.space(4)
        Repeater {
          model: Model.toArray(popup.snapshotsList).slice(0, 6)
          delegate: Rectangle {
            id: snRow
            required property var modelData
            width: parent.width
            height: Style.space(34)
            radius: Math.max(2, popup._cardRadius() - 2)
            color: popup.cardBg
            border.width: Style.spacing.hairline
            border.color: popup.cardBorder

            RowLayout {
              anchors.fill: parent
              anchors.leftMargin: Style.space(8)
              anchors.rightMargin: Style.space(8)
              spacing: Style.space(6)

              Column {
                Layout.fillWidth: true
                spacing: 0
                PlainText { width: parent.width; elide: Text.ElideRight; text: snRow.modelData.dataset; color: popup.fg; font.family: Style.font.family; font.pixelSize: Style.font.caption; font.bold: true }
                PlainText { width: parent.width; elide: Text.ElideRight; text: "@" + snRow.modelData.name; color: popup.muted; font.family: Style.font.family; font.pixelSize: Math.max(8, Style.font.caption - 2) }
              }
              PlainText {
                text: Model.formatBytes(snRow.modelData.usedBytes)
                color: popup.accent
                font.family: Style.font.family
                font.pixelSize: Math.max(9, Style.font.caption - 1)
                font.bold: true
              }
              PlainText {
                visible: Number(snRow.modelData.epoch) > 0
                text: Model.formatAge(snRow.modelData.epoch, popup.nowEpochSec)
                color: popup.muted
                font.family: Style.font.family
                font.pixelSize: Math.max(8, Style.font.caption - 2)
              }
            }
          }
        }
      }
    }
  }
}
