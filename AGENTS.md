# AGENTS.md — Working with Lukou

This repository is **Lukou (路口)**, an open-source macOS 14+ native local proxy client (Swift 6 + SwiftUI + Chromium MV3 extension + Mihomo sidecar).

## Quick Commands

| Task | Command |
|---|---|
| Full install (build + browser bridge + launch) | `./scripts/install.sh --applications` |
| Build only (`build/Lukou.app`) | `./scripts/build-macos-app.sh` |
| Health check (human / JSON) | `./scripts/doctor.sh` / `./scripts/doctor.sh --json` |
| Run all tests (Swift + Node) | `./scripts/test.sh` |
| Package dual-arch DMG/ZIP + SHA256SUMS | `./scripts/package-macos-release.sh --arch all` |
| End-to-end release (+ optional GH Release) | `./scripts/release.sh --version 2.0.0 --publish --draft` |
| Diagnose routing issues (debug mode) | `node scripts/lukou-diagnose.mjs --page example.com --since 10m` |

## Safety & Privacy Boundaries

1. **Zero system side effects**: Never invoke `networksetup`, modify macOS system proxy/DNS/routes, create TUN interfaces, or register LaunchAgents/LaunchDaemons.
2. **Loopback only**: Local proxy listens exclusively on `127.0.0.1:17890` (`allow-lan: false`).
3. **Zero credential leaks**: Never echo or commit `~/.lukou/proxies.conf`, proxy passwords, subscription URLs, or personal browsing domains. Keep `~/.lukou/` at `0700` and files at `0600`.
4. **Decoupled group routing**: Rules in `~/.lukou/rules.conf` should target user-defined proxy groups (default `通用代理` or custom groups) or built-in actions (`DIRECT`, `REJECT`, `REJECT-DROP`), never individual nodes. Do not bundle third-party website lists or personal rules in the repository.

## Build & Code Conventions

- Always compile Swift using full Xcode (`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`).
- Keep `LukouKit` free of AppKit/SwiftUI UI dependencies (except `TrafficLightIcon.swift` vector renderer).
- Preserve deterministic Chromium extension ID (`gfjndclcpfaagfagoeanadbdlppkkgga`) and Native Messaging host name (`com.lukou.browser`).
- Never introduce personal paths, usernames, vendor names, or visited domains into source, tests, or documentation.
- Run `./scripts/test.sh` before finishing any code change.
