# NasLens

Read-only TrueNAS SCALE and TrueNAS CORE cockpit for the [Omarchy](https://omarchy.org) desktop shell.

![NasLens preview](preview.png)

## Features

- **Live System Vitals, Total Storage & ZFS Pools (`Pools` tab):** Displays a CPU Load / System RAM / Uptime vitals strip, an aggregate **Total TrueNAS Storage** capacity bar (used / total + `%` across all pools), ZFS pool ONLINE/DEGRADED health badges, per-pool capacity bars, disk counts, a 2-column drive thermal grid, and a 1-click **Open Web UI** icon right in the header and Pools tab.
- **Apps & Shares (`Apps & Shares` tab):** Lists TrueNAS SCALE apps (supports both Electric Eel `/api/v2.0/app` and earlier `/api/v2.0/chart/release`) with status dots, version, update badge, action-bound 2-click **Start / Restart / Stop** controls (hideable via `readOnlyMode`), and 1-click portal open, plus active SMB and NFS shares with **per-share ZFS dataset usage (`used / total`, `%`, and progress bar)**.
- **Snapshots, Alerts & Opt-In Desktop Notifications (`Alerts` tab):** Shows active TrueNAS system alerts sorted by severity alongside recent ZFS snapshots, with optional `desktopNotifications` (`notify-send`) when a pool degrades or a drive reaches `warnTempC`.
- **In-panel Setup & On-Demand LAN Discovery:** Enter your TrueNAS URL and API key directly inside the panel (with built-in TrueNAS Web UI instructions, a `← Back` button, and always-accessible tabs) or click **Discover LAN** to probe local mDNS (`truenas.local`) on demand.
- **Selectable bar indicator:** Compact monochrome icon by default (tinted by connected/warning/critical status), or toggle the inline `Icon` / `Pill` switcher in the header to display live total TrueNAS storage usage `%` or alert counts in the bar.
- **7 built-in languages:** English, Danish, German, Spanish, French, Japanese, and Brazilian Portuguese.

## Security & Privacy

- **Action-bound 2-click app controls & read-only mode:** App Start/Stop/Restart confirmations are strictly bound to exact `(appName, state, action)` tuples, clear automatically on live updates, and can be disabled completely via `readOnlyMode: true`.
- **Bounded clipboard paste:** API key pasting (`Paste` button, `Ctrl+V`, `Shift+Insert`, middle-click) is routed through the helper with a 512-byte cap, 1.5s deadline, and key-format validation before returning text to QML.
- **Private `0600` credential storage:** Credentials are sent to the helper over `stdin` (never command-line arguments) and stored atomically (`mkstemp` + `fsync` + `os.replace`) in `~/.config/omarchy/nas-lens/config.json` with `0600` permissions, `O_NOFOLLOW | O_NONBLOCK`, and UID verification. Permissive legacy files are auto-tightened to `0600` and refused until re-saved.
- **Origin-bound API key reuse:** Saved API keys are strictly bound to the exact normalized `(scheme, host, port)` origin — changing the TrueNAS host or port never reuses the previous host's key.
- **Strict HTTPS & pre-request TOFU TLS certificate pinning:** HTTPS is strictly required for all TrueNAS connections so your API key is never transmitted over plaintext HTTP on any network. Self-signed TrueNAS certificates prompt you to verify and pin the SHA-256 leaf fingerprint, and NasLens verifies the peer certificate before sending the `Authorization` header.
- **No-redirect & wall-clock bounded HTTP(S):** Redirects (`3xx`) are rejected, responses are capped at 512 KiB, and `read1()` chunk reads enforce strict monotonic wall-clock deadlines.
- **Zero unsolicited discovery:** LAN mDNS lookup only runs when you explicitly click **Discover LAN**.

## Setup

1. Open your TrueNAS Web UI → click the top-right **User** icon → **API Keys** → **Add**.
2. Click the NasLens icon in the Omarchy bar, enter your TrueNAS URL (e.g. `https://truenas.local`), paste your API key, and click **Connect & Save**.
3. If your TrueNAS server uses a self-signed certificate, verify the displayed SHA-256 fingerprint and click **Trust & Pin Certificate**.

## Configuration

| Setting | Default | Description |
| --- | --- | --- |
| `barDisplay` | `icon` | `icon` (compact icon) or `pill` (icon + usage/alerts). Also toggleable inside the panel header. |
| `refreshIntervalSec` | `30` | Telemetry poll interval in seconds (`10`–`300`). |
| `warnUsagePct` | `85` | Pool usage percentage threshold for warning highlights (`50`–`98`). |
| `warnTempC` | `50` | Drive temperature threshold in °C for warning highlights (`35`–`75`). |

## Requirements

- `python3` (standard library only, no third-party packages)
- TrueNAS SCALE or TrueNAS CORE with REST API v2.0 enabled
- Optional: `avahi-browse` (for on-demand LAN discovery), `xdg-open` (for Web UI links)

## Installation & Removal

Install from the Omarchy Plugin Marketplace (or clone into `~/.config/omarchy/plugins/io.github.yanntalhouarne.nas-lens` and add `io.github.yanntalhouarne.nas-lens` to your Omarchy bar):

```bash
omarchy plugin install io.github.yanntalhouarne.nas-lens
```

To remove NasLens, uninstall via Omarchy and optionally remove `~/.config/omarchy/nas-lens/config.json`:

```bash
omarchy plugin remove io.github.yanntalhouarne.nas-lens
```

## License

MIT — see [LICENSE](LICENSE).
