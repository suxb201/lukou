<div align="center">

<img src="docs/assets/hero.jpg" alt="路口 Lukou — macOS 原生本地代理" width="100%" />

# 路口 · Lukou

**macOS 原生本地 HTTP/SOCKS5 代理 —— 零 TUN、零系统代理、零 HTTPS 解密。**

[![macOS 14+](https://img.shields.io/badge/macOS-14.0%2B-0b0f14?style=flat-square&logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Swift 6](https://img.shields.io/badge/Swift-6.0-F05138?style=flat-square&logo=swift&logoColor=white)](https://swift.org/)
[![Core: Mihomo](https://img.shields.io/badge/Core-Mihomo%20v1.19.30-3b82f6?style=flat-square)](https://github.com/MetaCubeX/mihomo)
[![License: Unlicense](https://img.shields.io/badge/License-Unlicense-22c55e?style=flat-square)](LICENSE)
[![AI Ready](https://img.shields.io/badge/AI%20Ready-llms.txt-a855f7?style=flat-square)](llms.txt)

[English](README.md) · **简体中文** · [架构](docs/architecture.md) · [`llms.txt`](llms.txt) · [安全边界](SECURITY.md)

</div>

---

## 核心特性

- **三层解耦路由**：`节点 (proxies.conf) → 分组 (selectors.json) ← 规则 (rules.conf)`。节点过期只需在分组切一次，不改规则、不内置任何网站名单。
- **严格本地边界**：仅监听 `127.0.0.1:17890`（`allow-lan: false`），不碰系统代理、DNS、路由与 TUN，原样转发 TLS。
- **浏览器扩展（MV3）**：按域名实时展示请求状态、`<video>` 卡顿与 `分组 → 节点` 出口，下拉一键改策略并立即断开旧连接。
- **原生与极速**：Swift 6 + SwiftUI（`@Observable`），16 路并发测速与一键选最快，内核为 SHA-256 校验的 [Mihomo](https://github.com/MetaCubeX/mihomo) 独立子进程。
- **多协议导入**：支持 SS / SSR / SOCKS5 / Trojan / AnyTLS / VLESS（Reality）/ VMess / Hysteria2 / TUIC（v4/v5），兼容分享链接、Base64 与 Surge `[Proxy]`。

## 快速安装

**交给 AI 安装**（Claude Code / Codex / Cursor / Antigravity）：

```text
克隆 Lukou，阅读 llms.txt 和 AGENTS.md，运行 ./scripts/install.sh --applications，并用 ./scripts/doctor.sh --json 验收。不要改动 macOS 系统代理或 DNS。
```

**手动安装**（需 macOS 14+ 与 `/Applications/Xcode.app`）：

```bash
git clone <repository-url> && cd lukou
./scripts/install.sh --applications
./scripts/doctor.sh
```

> 浏览器扩展首次需在 `chrome://extensions` 开启开发者模式，加载 `~/.lukou/browser/extension`，之后更新自动重载。

## 配置目录（`~/.lukou/`，`0700` / `0600`）

| 文件 | 作用 |
|---|---|
| `proxies.conf` | 每行一个代理分享链接（含凭据，勿外传）。 |
| `selectors.json` | 策略分组（默认 `通用代理` 及自定义分组）、筛选正则与当前节点。 |
| `rules.conf` | Surge 风格规则（`DOMAIN`、`DOMAIN-SUFFIX`、`DOMAIN-KEYWORD`、`IP-CIDR`、`FINAL`）。 |
| `AGENTS.md` | 给本机 AI Agent 的配置边界说明（自动维护）。 |

## 构建、测试与自动打包

```bash
./scripts/test.sh                                  # 运行 Swift + 浏览器扩展测试
./scripts/build-macos-app.sh --arch arm64          # 构建并签名 build/Lukou.app
./scripts/package-macos-release.sh --arch all      # 双架构 .dmg + .zip + SHA256SUMS.txt
./scripts/release.sh --version 2.0.0 --publish     # 一键测试、打包并发布 GitHub Release
```

CI 与打 Tag（`v*`）自动发布模板见 [`docs/workflows/`](docs/workflows/) · 协议：[Unlicense](LICENSE) 与 [第三方声明](THIRD_PARTY_NOTICES.md)。
