<div align="center">

<img src="docs/assets/hero.jpg" alt="Lukou — Native macOS Local Proxy" width="100%" />

# Lukou · 路口

**Native macOS local HTTP/SOCKS5 proxy — zero TUN, zero system proxy, zero MITM.**

[![macOS 14+](https://img.shields.io/badge/macOS-14.0%2B-0b0f14?style=flat-square&logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Swift 6](https://img.shields.io/badge/Swift-6.0-F05138?style=flat-square&logo=swift&logoColor=white)](https://swift.org/)
[![Core: Mihomo](https://img.shields.io/badge/Core-Mihomo%20v1.19.30-3b82f6?style=flat-square)](https://github.com/MetaCubeX/mihomo)
[![License: Unlicense](https://img.shields.io/badge/License-Unlicense-22c55e?style=flat-square)](LICENSE)
[![AI Ready](https://img.shields.io/badge/AI%20Ready-llms.txt-a855f7?style=flat-square)](llms.txt)

**English** · [简体中文](README.zh-CN.md) · [Architecture](docs/architecture.md) · [`llms.txt`](llms.txt) · [Security](SECURITY.md)

</div>

---

## Highlights

- **Decoupled Routing**: `Nodes (proxies.conf) → Groups (selectors.json) ← Rules (rules.conf)`. Swap an expired node once in its group — zero rule edits, zero bundled site lists.
- **Strict Local Boundary**: Listens only on `127.0.0.1:17890` (`allow-lan: false`). Never touches macOS system proxy, DNS, routes, or TUN; never decrypts HTTPS.
- **Browser Extension (MV3)**: Per-domain request status, stalled `<video>` detection, live `Group → Node` exit path, and one-click rule switching with immediate connection teardown.
- **Fast & Native**: Swift 6 + SwiftUI (`@Observable`), 16-way concurrent latency testing with one-click fastest selection, backed by a SHA-256-verified [Mihomo](https://github.com/MetaCubeX/mihomo) sidecar.
- **8+ Protocols**: SS, SSR, SOCKS5, Trojan, AnyTLS, VLESS (Reality), VMess, Hysteria2, TUIC (v4/v5) — import via share URIs, Base64, or Surge `[Proxy]`.

## Quick Install

**With AI** (Claude Code / Codex / Cursor / Antigravity):

```text
Clone Lukou, read llms.txt and AGENTS.md, run ./scripts/install.sh --applications, and verify with ./scripts/doctor.sh --json. Do not touch macOS system proxy or DNS.
```

**Manual** (requires macOS 14+ and `/Applications/Xcode.app`):

```bash
git clone <repository-url> && cd lukou
./scripts/install.sh --applications
./scripts/doctor.sh
```

> Load the browser extension once in `chrome://extensions` → **Developer Mode** → **Load unpacked** → `~/.lukou/browser/extension`. Subsequent updates auto-reload.

## Configuration (`~/.lukou/`, `0700` / `0600`)

| File | Role |
|---|---|
| `proxies.conf` | One proxy share URI per line (never share or commit). |
| `selectors.json` | Proxy groups (default `通用代理` + custom), regex filters, active node. |
| `rules.conf` | Surge-style rules (`DOMAIN`, `DOMAIN-SUFFIX`, `DOMAIN-KEYWORD`, `IP-CIDR`, `FINAL`). |
| `AGENTS.md` | Local config guide for AI agents (auto-maintained). |

## Build, Test & Package

```bash
./scripts/test.sh                                  # Swift + browser extension tests
./scripts/build-macos-app.sh --arch arm64          # Build signed build/Lukou.app
./scripts/package-macos-release.sh --arch all      # Dual-arch .dmg + .zip + SHA256SUMS.txt
./scripts/release.sh --version 2.0.0 --publish     # Test, package & publish GitHub Release
```

CI & tag-release (`v*`) workflows: [`docs/workflows/`](docs/workflows/) · License: [Unlicense](LICENSE) & [Third-Party Notices](THIRD_PARTY_NOTICES.md).
