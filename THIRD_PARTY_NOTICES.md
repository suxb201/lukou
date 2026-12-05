# Third-party notices

## Mihomo

Lukou packages the unmodified macOS executable from
[MetaCubeX/mihomo v1.19.30](https://github.com/MetaCubeX/mihomo/tree/v1.19.30).

- License: GNU General Public License v3.0 (`GPL-3.0-only`)
- Copyright: the Mihomo contributors
- Release source: <https://github.com/MetaCubeX/mihomo/releases/tag/v1.19.30>
- Corresponding source archive: <https://github.com/MetaCubeX/mihomo/archive/refs/tags/v1.19.30.tar.gz>
- Bundled license text: `LICENSES/mihomo-GPL-3.0.txt`
- Upstream license text: <https://github.com/MetaCubeX/mihomo/blob/v1.19.30/LICENSE>

The binary is downloaded by `scripts/fetch-mihomo.sh` and verified against the SHA-256 digest
published on the official GitHub release. It runs as a separate sidecar process and communicates
with Lukou over a loopback control API. Lukou does not claim ownership of Mihomo and is not
affiliated with or endorsed by MetaCubeX or its contributors.

Mihomo is provided under GPL-3.0 without warranty. Recipients may obtain, study, modify, and
redistribute its corresponding source under that license. The versioned source links above match
the executable bundled by this release.
