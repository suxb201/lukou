#!/bin/bash
# Read-only environment & health check for Lukou (human & --json output for AI agents).
# Never prints proxy passwords, tokens, node IPs, or personal domains.
set -euo pipefail

json_mode=false
if [ "${1:-}" = "--json" ]; then
  json_mode=true
fi

lukou_script_dir="$(cd "$(dirname "$0")" && pwd)"
lukou_repo_dir="$(cd "$lukou_script_dir/.." && pwd)"
app_path="$lukou_repo_dir/build/Lukou.app"
if [ ! -d "$app_path" ] && [ -d "/Applications/Lukou.app" ]; then
  app_path="/Applications/Lukou.app"
fi

macos_ver="$(sw_vers -productVersion 2>/dev/null || echo unknown)"
has_xcode=false
[ -d "/Applications/Xcode.app/Contents/Developer" ] && has_xcode=true

has_app=false
codesign_ok=false
if [ -d "$app_path" ]; then
  has_app=true
  if codesign --verify --strict "$app_path" >/dev/null 2>&1; then
    codesign_ok=true
  fi
fi

has_config_dir=false
config_perm=""
if [ -d "$HOME/.lukou" ]; then
  has_config_dir=true
  config_perm="$(stat -f '%Lp' "$HOME/.lukou" 2>/dev/null || echo "")"
fi

app_running=false
pgrep -f "Lukou\.app/Contents/MacOS/Lukou" >/dev/null 2>&1 && app_running=true

mihomo_running=false
pgrep -f "Lukou\.app/Contents/Resources/mihomo" >/dev/null 2>&1 && mihomo_running=true

port_open=false
if nc -z -G 1 127.0.0.1 17890 >/dev/null 2>&1; then
  port_open=true
fi

ext_installed=false
ext_build_id=""
if [ -f "$HOME/.lukou/browser/extension/build-id.mjs" ]; then
  ext_installed=true
  ext_build_id="$(sed -n 's/.*BUILD_ID = "\([0-9a-f]*\)".*/\1/p' "$HOME/.lukou/browser/extension/build-id.mjs")"
fi

helper_installed=false
[ -x "$HOME/.lukou/browser/LukouBrowserHost" ] && helper_installed=true

manifests_found=0
for dir in \
  "$HOME/Library/Application Support/net.imput.helium/NativeMessagingHosts" \
  "$HOME/Library/Application Support/Google/Chrome/NativeMessagingHosts" \
  "$HOME/Library/Application Support/Chromium/NativeMessagingHosts" \
  "$HOME/Library/Application Support/Microsoft Edge/NativeMessagingHosts" \
  "$HOME/Library/Application Support/BraveSoftware/Brave-Browser/NativeMessagingHosts"; do
  [ -f "$dir/com.lukou.browser.json" ] && manifests_found=$((manifests_found + 1))
done

bridge_online=false
if [ "$helper_installed" = true ] && command -v node >/dev/null 2>&1; then
  bridge_online="$(node -e '
    const { spawnSync } = require("node:child_process");
    const req = Buffer.from(JSON.stringify({ protocolVersion: 3, type: "resolve-routes", requestId: "doctor", hosts: [] }));
    const frame = Buffer.alloc(4 + req.length);
    frame.writeUInt32LE(req.length, 0);
    req.copy(frame, 4);
    const out = spawnSync(process.env.HOME + "/.lukou/browser/LukouBrowserHost", [], { input: frame, timeout: 3000 });
    if (out.stdout && out.stdout.length > 4) {
      const len = out.stdout.readUInt32LE(0);
      const reply = JSON.parse(out.stdout.subarray(4, 4 + len).toString("utf8"));
      process.stdout.write(reply.online ? "true" : "false");
    } else {
      process.stdout.write("false");
    }
  ' 2>/dev/null || echo false)"
fi

if [ "$json_mode" = true ]; then
  cat <<JSON
{
  "macosVersion": "$macos_ver",
  "xcodeAvailable": $has_xcode,
  "appBuilt": $has_app,
  "appSigned": $codesign_ok,
  "configDirExists": $has_config_dir,
  "configDirPermissions": "$config_perm",
  "appRunning": $app_running,
  "mihomoRunning": $mihomo_running,
  "proxyPort17890Listening": $port_open,
  "extensionInstalled": $ext_installed,
  "extensionBuildId": "$ext_build_id",
  "browserHelperInstalled": $helper_installed,
  "nativeMessagingManifests": $manifests_found,
  "browserBridgeOnline": $bridge_online
}
JSON
else
  check() { [ "$1" = "true" ] && printf "  [OK]   %s\n" "$2" || printf "  [MISS] %s\n" "$2"; }
  echo "Lukou Doctor (macOS $macos_ver)"
  check "$has_xcode" "Xcode toolchain (/Applications/Xcode.app)"
  check "$has_app" "Lukou.app bundle ($app_path)"
  check "$codesign_ok" "Lukou.app code signature"
  check "$has_config_dir" "Config directory ~/.lukou (mode: ${config_perm:-none})"
  check "$app_running" "Lukou.app running"
  check "$mihomo_running" "Mihomo core running"
  check "$port_open" "Local proxy 127.0.0.1:17890 listening"
  check "$ext_installed" "Browser extension installed (build: ${ext_build_id:-none})"
  check "$helper_installed" "LukouBrowserHost helper installed"
  echo "  [INFO] Native Messaging manifests installed: $manifests_found"
  check "$bridge_online" "Browser bridge live handshake"
fi
