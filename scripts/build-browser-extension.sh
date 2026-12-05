#!/bin/bash
set -euo pipefail
lukou_script_dir="$(cd "$(dirname "$0")" && pwd)"
lukou_repo_dir="$(cd "$lukou_script_dir/.." && pwd)"
lukou_extension_dir="$lukou_repo_dir/build/browser-extension"
lukou_tools_dir="$lukou_repo_dir/macos/.tools"
mkdir -p "$lukou_extension_dir/icons" "$lukou_tools_dir"
for lukou_obsolete in sidepanel.html sidepanel.css sidepanel.mjs; do
  rm -f "$lukou_extension_dir/$lukou_obsolete"
done
for lukou_file in manifest.json build-id.mjs video-watch.js icon.mjs core.mjs request-summary.mjs background.mjs popup.html popup.css popup.mjs; do
  cp "$lukou_repo_dir/browser-extension/$lukou_file" "$lukou_extension_dir/$lukou_file"
done
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
xcrun --sdk macosx swiftc -parse-as-library \
  "$lukou_repo_dir/macos/Sources/LukouKit/TrafficLightIcon.swift" \
  "$lukou_repo_dir/scripts/render-browser-icons.swift" \
  -o "$lukou_tools_dir/render-browser-icons"
"$lukou_tools_dir/render-browser-icons" "$lukou_extension_dir/icons"
echo "$lukou_extension_dir"
