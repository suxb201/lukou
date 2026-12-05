#!/bin/bash

set -euo pipefail

lukou_script_dir="$(cd "$(dirname "$0")" && pwd)"
lukou_repo_dir="$(cd "$lukou_script_dir/.." && pwd)"
lukou_output_dir="$lukou_repo_dir/macos/.tools"
lukou_source="$lukou_output_dir/LukouLogo-v6-traffic-light.png"
lukou_output="$lukou_output_dir/AppIcon.icns"
lukou_iconset="$(mktemp -d "${TMPDIR:-/tmp}/lukou-icon.XXXXXX.iconset")"

cleanup() {
  rm -rf "$lukou_iconset"
}
trap cleanup EXIT

mkdir -p "$lukou_output_dir"
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
xcrun --sdk macosx swiftc -parse-as-library \
  "$lukou_repo_dir/macos/Sources/LukouKit/TrafficLightIcon.swift" \
  "$lukou_repo_dir/scripts/render-macos-icon.swift" \
  -o "$lukou_output_dir/render-macos-icon"
"$lukou_output_dir/render-macos-icon" "$lukou_source"

sips -z 16 16 "$lukou_source" --out "$lukou_iconset/icon_16x16.png" >/dev/null
sips -z 32 32 "$lukou_source" --out "$lukou_iconset/icon_16x16@2x.png" >/dev/null
sips -z 32 32 "$lukou_source" --out "$lukou_iconset/icon_32x32.png" >/dev/null
sips -z 64 64 "$lukou_source" --out "$lukou_iconset/icon_32x32@2x.png" >/dev/null
sips -z 128 128 "$lukou_source" --out "$lukou_iconset/icon_128x128.png" >/dev/null
sips -z 256 256 "$lukou_source" --out "$lukou_iconset/icon_128x128@2x.png" >/dev/null
sips -z 256 256 "$lukou_source" --out "$lukou_iconset/icon_256x256.png" >/dev/null
sips -z 512 512 "$lukou_source" --out "$lukou_iconset/icon_256x256@2x.png" >/dev/null
sips -z 512 512 "$lukou_source" --out "$lukou_iconset/icon_512x512.png" >/dev/null
sips -z 1024 1024 "$lukou_source" --out "$lukou_iconset/icon_512x512@2x.png" >/dev/null

iconutil -c icns "$lukou_iconset" -o "$lukou_output"
echo "$lukou_output"
