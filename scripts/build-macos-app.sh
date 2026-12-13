#!/bin/bash
# Builds Lukou.app (release) for arm64 or x86_64 with verified Mihomo sidecar and MV3 extension.
# Usage: ./scripts/build-macos-app.sh [--arch arm64|x86_64] [--version X.Y.Z] [--output PATH]

set -euo pipefail

lukou_script_dir="$(cd "$(dirname "$0")" && pwd)"
lukou_repo_dir="$(cd "$lukou_script_dir/.." && pwd)"
lukou_package_dir="$lukou_repo_dir/macos"
lukou_developer_dir="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
lukou_sign_identity="${LUKOU_CODE_SIGN_IDENTITY:--}"
target_arch="${LUKOU_ARCH:-$(uname -m)}"
override_version=""
lukou_app_dir=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --arch)
      target_arch="${2:-}"
      shift 2
      ;;
    --version)
      override_version="${2#v}"
      shift 2
      ;;
    --output)
      lukou_app_dir="${2:-}"
      shift 2
      ;;
    -h|--help)
      sed -n '2,3p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

case "$target_arch" in
  arm64|x86_64) ;;
  amd64) target_arch="x86_64" ;;
  *) echo "Unsupported architecture: $target_arch (expected arm64 or x86_64)" >&2; exit 1 ;;
esac

if [ -z "$lukou_app_dir" ]; then
  if [ "$target_arch" = "$(uname -m)" ]; then
    lukou_app_dir="$lukou_repo_dir/build/Lukou.app"
  else
    lukou_app_dir="$lukou_repo_dir/build/$target_arch/Lukou.app"
  fi
fi

# shellcheck source=/dev/null
source "$lukou_package_dir/Support/mihomo-version.env"

if [ ! -d "$lukou_developer_dir" ]; then
  echo "Full Xcode is required at /Applications/Xcode.app" >&2
  exit 1
fi
export DEVELOPER_DIR="$lukou_developer_dir"

lukou_mihomo_path="$("$lukou_script_dir/fetch-mihomo.sh" --arch "$target_arch")"
"$lukou_script_dir/build-macos-icon.sh" >/dev/null
bash "$lukou_script_dir/build-browser-extension.sh" >/dev/null

swift build --package-path "$lukou_package_dir" -c release --arch "$target_arch" \
  -Xswiftc -debug-prefix-map -Xswiftc "$lukou_repo_dir=." \
  -Xswiftc -file-prefix-map -Xswiftc "$lukou_repo_dir=." >&2
lukou_bin_dir="$(swift build --package-path "$lukou_package_dir" -c release --arch "$target_arch" --show-bin-path)"

rm -rf "$lukou_app_dir"
mkdir -p "$lukou_app_dir/Contents/MacOS" \
         "$lukou_app_dir/Contents/Resources" \
         "$lukou_app_dir/Contents/Resources/Licenses"

cp "$lukou_bin_dir/Lukou" "$lukou_app_dir/Contents/MacOS/Lukou"
cp "$lukou_bin_dir/LukouBrowserHost" "$lukou_app_dir/Contents/MacOS/LukouBrowserHost"
strip -S -x "$lukou_app_dir/Contents/MacOS/Lukou" "$lukou_app_dir/Contents/MacOS/LukouBrowserHost"
cp -R "$lukou_repo_dir/build/browser-extension" "$lukou_app_dir/Contents/Resources/browser-extension"
cp "$lukou_package_dir/Support/Info.plist" "$lukou_app_dir/Contents/Info.plist"

if [ -n "$override_version" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $override_version" "$lukou_app_dir/Contents/Info.plist"
fi
/usr/libexec/PlistBuddy -c "Add :LukouMihomoVersion string $lukou_mihomo_version" "$lukou_app_dir/Contents/Info.plist"

cp "$lukou_mihomo_path" "$lukou_app_dir/Contents/Resources/mihomo"
cp "$lukou_package_dir/.tools/AppIcon.icns" "$lukou_app_dir/Contents/Resources/AppIcon.icns"
cp "$lukou_repo_dir/THIRD_PARTY_NOTICES.md" "$lukou_app_dir/Contents/Resources/THIRD_PARTY_NOTICES.md"
cp "$lukou_repo_dir/LICENSES/mihomo-GPL-3.0.txt" "$lukou_app_dir/Contents/Resources/Licenses/mihomo-GPL-3.0.txt"
chmod 755 "$lukou_app_dir/Contents/Resources/mihomo"
xattr -cr "$lukou_app_dir"

if [ "$lukou_sign_identity" = "-" ]; then
  codesign --force --sign - "$lukou_app_dir/Contents/MacOS/LukouBrowserHost" >/dev/null 2>&1
  codesign --force --sign - "$lukou_app_dir/Contents/Resources/mihomo" >/dev/null 2>&1
  codesign --force --sign - "$lukou_app_dir" >/dev/null 2>&1
else
  codesign --force --options runtime --timestamp --sign "$lukou_sign_identity" \
    "$lukou_app_dir/Contents/MacOS/LukouBrowserHost" >/dev/null
  codesign --force --options runtime --timestamp --sign "$lukou_sign_identity" \
    "$lukou_app_dir/Contents/Resources/mihomo" >/dev/null
  codesign --force --options runtime --timestamp --sign "$lukou_sign_identity" \
    "$lukou_app_dir" >/dev/null
fi

codesign --verify --strict "$lukou_app_dir" >/dev/null
echo "$lukou_app_dir"
