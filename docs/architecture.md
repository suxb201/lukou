# Architecture

Lukou is a native macOS 14+ (Swift 6 + SwiftUI) local proxy client paired with an unmodified [Mihomo](https://github.com/MetaCubeX/mihomo) sidecar and a Chromium Manifest V3 extension.

## System Topology

```mermaid
flowchart LR
  subgraph Browser["Chromium Browser (Chrome / Helium / Chromium / Edge / Brave)"]
    Pages["Tabs & webRequest"]
    Ext["MV3 Extension\n(background.mjs + popup)"]
    Pages --> Ext
  end

  subgraph Localhost["macOS Loopback Only (127.0.0.1)"]
    Relay["RelayServer :17890\n(HTTP + SOCKS5)"]
    Mihomo["Mihomo Sidecar\n(Mixed Port + Bearer API)"]
    Host["LukouBrowserHost\n(Native Messaging stdio)"]
    App["Lukou.app\n(@Observable AppModel)"]
  end

  Pages -- "TCP / TLS passthrough" --> Relay
  Relay -- "Internal mixed port" --> Mihomo
  Mihomo --> Upstream["Proxy Groups\n(Proxy · Custom Groups · DIRECT)"]

  Ext -- "Native Messaging (com.lukou.browser)" --> Host
  Host -- "Unix Domain Socket (~/.lukou/runtime/browser.sock, 0600)" --> App
  App -- "Loopback Control API (random per-boot secret)" --> Mihomo
```

## Processes & Trust Boundaries

1. **`Lukou.app` (`macos/Sources/Lukou/`)**:
   - SwiftUI application built on macOS 14 `@Observable` (`AppModel` + `AppModel+Actions`).
   - Maintains O(1) derived indices (`parsedRules`, `ruleFindings`, `nodeByID`, `groupsByNodeID`) and drives `RelayServer`, `MihomoCoreDriver`, and `BrowserLocalChannel`.
   - Never mutates macOS system proxy, DNS, routing tables, or TUN interfaces.
2. **`mihomo` sidecar**:
   - Official unmodified macOS binary verified by SHA-256 (`scripts/fetch-mihomo.sh`).
   - Configuration is synthesized from `~/.lukou/{proxies.conf,selectors.json,rules.conf}` into `~/.lukou/runtime/config.yaml` (`0600`) with a random per-launch API secret.
   - Switching nodes, testing latency, and reloading rules happen over loopback HTTP APIs without restarting unrelated connections.
3. **`LukouBrowserHost` (`macos/Sources/LukouBrowserHost/`)**:
   - Lightweight stdio Native Messaging bridge launched by Chromium (`com.lukou.browser`).
   - Forwards browser observations, route lookups, and per-domain rule edits to `Lukou.app` over the `0600` Unix domain socket and reports the on-disk `extensionBuildId` so the extension auto-reloads after upgrades.

## `LukouKit` Module Layout

| Directory | Responsibilities |
|---|---|
| `Models/` | `ProxyNode`, `RoutingRules` (single canonical CSV parser, `CompiledRuleSet`, `IPAddress`, `DomainNameGrouping`), `ProxyGrouping` (neutral default group bootstrap & regex filters), `RuleAudit`, `RelayConnection`, `SmartProxy`, `BrowserObservation`. |
| `Configuration/` | `EditableConfigurationStore` (`proxies.conf` / `rules.conf` / `AGENTS.md`), `ProxySelectorConfiguration` (`selectors.json` + `preferredNodeName` re-pinning), `MihomoConfigExporter` (clean YAML/JSON export with `unified-delay: true` and empty-group fallback), `BrowserIntegrationInstaller` (atomic `0700` helper & manifest install). |
| `Parsing/` | `ProxyURIParser` (SS, SSR, SOCKS5, Trojan, AnyTLS, VLESS/Reality, VMess, Hysteria2, TUIC v4/v5) and `ProxyImportService` (URI lines, Base64 subscriptions, Surge `[Proxy]`). |
| `Core/` | `RelayServer` + `RelayParsers` + `RelayTable` (loopback HTTP/SOCKS5 relay, cleartext TLS SNI inspection, 10s upstream dial timeout & half-close linger), `MihomoCoreDriver` (lifecycle, 16-way streaming `generate_204` delay tests, log rotation), `SocketOwnerResolver`, `DirectRouteProbe`, `BrowserLocalChannel`, `BrowserRouteInspector`, `SecureFile`, `DebugLog`. |

## Routing & Failure Semantics

- **Three-Layer Decoupling**: `Nodes (proxies.conf) → Groups (selectors.json) ← Rules (rules.conf)`. Rules reference proxy groups (default `通用代理` or any custom group) or built-in actions (`DIRECT`, `REJECT`, `REJECT-DROP`), never individual servers.
- **Strict Failure Definition**: A relay session is marked **Failed** only when the upstream never responds (dial failure, timeout, connection refused, or reset before first response byte). Client-initiated FINs (e.g., Chromium Happy Eyeballs racing multiple sockets) and post-response disconnects are never misclassified as failures.
- **Immediate Route Enforcement**: Whenever rules change (from the macOS app or browser extension), active connections whose resolved target changed are torn down on both `RelayServer` and Mihomo so the new route takes effect immediately.
- **`FINAL` vs `MATCH`**: User-facing `rules.conf` uses Surge-compatible `FINAL,<target>`; `MihomoConfigExporter` translates it to `MATCH,<target>` at export time.

## Browser Extension (`browser-extension/`)

- `core.mjs`: Stateful `ObservationTracker` with bounded ring buffers, dead-tab pruning (`pruneTabs`), stalled/slow-abort detection, and compact `<300 KB` `chrome.storage.session` snapshots.
- `request-summary.mjs`: Pure domain summarization, purpose-first policy tones, and diagnostic formatting shared with `scripts/lukou-diagnose.mjs`.
- `background.mjs`: MV3 service worker handling `webRequest`/`webNavigation`, Native Messaging bridge (`com.lukou.browser`), tab-scoped icon rendering (`icon.mjs`), and automatic `chrome.runtime.reload()` on `extensionBuildId` changes.
- `popup.{html,css,mjs}`: Dark-mode-native domain table showing live `Group → Exit Node` paths, `<video>` stall indicators (`video-watch.js`), and one-click per-domain policy switches.
