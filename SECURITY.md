# Security Policy

## Security Architecture

Lukou is engineered around minimal privilege and explicit local boundaries:

1. **Loopback Only**: The local proxy listens strictly on `127.0.0.1:17890` (`allow-lan: false`). No LAN exposure, no TUN virtual network adapter, no macOS system proxy or DNS mutation, and no kernel extensions.
2. **Zero TLS MITM**: Lukou never generates or installs a root CA and never decrypts HTTPS traffic. The local relay inspects only cleartext TLS ClientHello SNI and HTTP CONNECT hostnames.
3. **Ephemeral Per-Boot API Secret**: Each Mihomo launch generates a fresh high-entropy random Bearer token bound solely to loopback.
4. **Hardened File & Socket Permissions**:
   - `~/.lukou/` and `~/.lukou/runtime/` are created with mode `0700`.
   - `proxies.conf`, `selectors.json`, `rules.conf`, `config.yaml`, `mihomo.log`, and the private Unix domain socket (`browser.sock`) are written atomically with mode `0600` (POSIX `open` + `rename`, eliminating TOCTOU windows).
   - `~/.lukou/browser/LukouBrowserHost` is installed atomically with mode `0700`.
5. **Verified Sidecar Binary**: `scripts/fetch-mihomo.sh` downloads official MetaCubeX/mihomo releases and enforces SHA-256 verification before bundling.
6. **About the `"key"` Field in `browser-extension/manifest.json`**:
   - Chromium Native Messaging manifests (`com.lukou.browser.json`) require exact extension IDs in `allowed_origins` and forbid wildcards.
   - `browser-extension/manifest.json` includes a standard **RSA public key** (`SubjectPublicKeyInfo`, *not* a private key) solely so Chromium derives the deterministic unpacked extension ID `gfjndclcpfaagfagoeanadbdlppkkgga` on every user's machine.

## Reporting a Vulnerability

If you discover a security issue in Lukou:

1. **Do not** open a public issue with exploit details or user credentials.
2. Report it privately through GitHub Security Advisories on this repository once public, or contact the repository maintainer directly.
3. Include minimal reproduction steps, macOS version, and affected component (`LukouKit`, `LukouBrowserHost`, `browser-extension`, or build scripts).
