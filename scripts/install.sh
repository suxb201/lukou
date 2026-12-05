#!/bin/bash
# One-command installer for Lukou (macOS app + Chromium MV3 bridge & extension).
# Designed to work cleanly for both humans and AI coding agents.
#
# Usage:
#   ./scripts/install.sh [--browser all|chrome|helium|chromium|edge|brave|none] [--applications] [--no-launch]
set -euo pipefail

lukou_script_dir="$(cd "$(dirname "$0")" && pwd)"
lukou_repo_dir="$(cd "$lukou_script_dir/.." && pwd)"
browser_target="all"
install_to_applications=false
launch_app=true

while [ "$#" -gt 0 ]; do
  case "$1" in
    --browser)
      browser_target="${2:-all}"
      shift 2
      ;;
    --applications)
      install_to_applications=true
      shift
      ;;
    --no-launch)
      launch_app=false
      shift
      ;;
    -h|--help)
      sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

if [ "$(uname -s)" != "Darwin" ]; then
  echo "Lukou requires macOS 14.0 (Sonoma) or later." >&2
  exit 1
fi

macos_major="$(sw_vers -productVersion | awk -F. '{print $1}')"
if [ "${macos_major:-0}" -lt 14 ]; then
  echo "Lukou requires macOS 14.0+ (detected $(sw_vers -productVersion))." >&2
  exit 1
fi

if [ ! -d "/Applications/Xcode.app/Contents/Developer" ]; then
  echo "Full Xcode is required at /Applications/Xcode.app (Command Line Tools alone cannot build SwiftUI apps)." >&2
  exit 1
fi

echo "==> Building Lukou.app (release)"
app_path="$("$lukou_script_dir/build-macos-app.sh")"
echo "    Built: $app_path"

target_app="$app_path"
if [ "$install_to_applications" = true ]; then
  echo "==> Installing to /Applications/Lukou.app"
  rm -rf /Applications/Lukou.app
  cp -R "$app_path" /Applications/Lukou.app
  target_app="/Applications/Lukou.app"
fi

if [ "$browser_target" != "none" ]; then
  echo "==> Installing browser extension & Native Messaging host ($browser_target)"
  "$target_app/Contents/MacOS/LukouBrowserHost" --install "$browser_target" "$target_app"
fi

if [ "$launch_app" = true ]; then
  echo "==> Launching Lukou.app"
  open "$target_app"
fi

echo ""
echo "Lukou is ready."
echo "  App:            $target_app"
echo "  Local proxy:    127.0.0.1:17890 (HTTP & SOCKS5)"
echo "  Config dir:     ~/.lukou/ (proxies.conf, selectors.json, rules.conf)"
if [ "$browser_target" != "none" ]; then
  echo "  Browser ext:    ~/.lukou/browser/extension (load unpacked in chrome://extensions)"
fi
echo ""
echo "Next step: run ./scripts/doctor.sh to verify your installation."
