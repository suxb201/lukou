#!/bin/bash
# Packages signed macOS release artifacts (.dmg, .zip, browser-extension .zip, SHA256SUMS.txt).
# Supports single-arch or dual-arch (arm64 + x86_64) packaging and optional Apple notarization.
#
# Usage:
#   ./scripts/package-macos-release.sh [--arch arm64|x86_64|all] [--version X.Y.Z] [--out-dir DIR] [--skip-tests]

set -euo pipefail

lukou_script_dir="$(cd "$(dirname "$0")" && pwd)"
lukou_repo_dir="$(cd "$lukou_script_dir/.." && pwd)"
info_plist="$lukou_repo_dir/macos/Support/Info.plist"

default_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$info_plist")"
release_version="$default_version"
target_arch="$(uname -m)"
out_dir="$lukou_repo_dir/build/release"
skip_tests=false

while [ "$#" -gt 0 ]; do
  case "$1" in
    --arch)
      target_arch="${2:-}"
      shift 2
      ;;
    --version)
      release_version="${2#v}"
      shift 2
      ;;
    --out-dir)
      out_dir="${2:-}"
      shift 2
      ;;
    --skip-tests)
      skip_tests=true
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

case "$target_arch" in
  all) archs=(arm64 x86_64) ;;
  arm64|x86_64) archs=("$target_arch") ;;
  amd64) archs=(x86_64) ;;
  *) echo "Unsupported --arch: $target_arch (expected arm64, x86_64, or all)" >&2; exit 1 ;;
esac

if [ "$skip_tests" = false ]; then
  "$lukou_script_dir/test.sh" >&2
fi

mkdir -p "$out_dir"
rm -f "$out_dir"/Lukou-"$release_version"-*.zip \
      "$out_dir"/Lukou-"$release_version"-*.dmg \
      "$out_dir"/Lukou-"$release_version"-*.sha256 \
      "$out_dir/SHA256SUMS.txt"

notarize_if_configured() {
  local artifact="$1"
  local sign_id="${LUKOU_CODE_SIGN_IDENTITY:--}"
  if [ "$sign_id" = "-" ]; then
    return 0
  fi
  if [ -n "${APPLE_NOTARY_KEYCHAIN_PROFILE:-}" ]; then
    echo "==> Notarizing $(basename "$artifact") via keychain profile" >&2
    xcrun notarytool submit "$artifact" --keychain-profile "$APPLE_NOTARY_KEYCHAIN_PROFILE" --wait >&2
  elif [ -n "${APPLE_ID:-}" ] && [ -n "${APPLE_TEAM_ID:-}" ] && [ -n "${APPLE_APP_SPECIFIC_PASSWORD:-}" ]; then
    echo "==> Notarizing $(basename "$artifact") via Apple ID" >&2
    xcrun notarytool submit "$artifact" \
      --apple-id "$APPLE_ID" \
      --team-id "$APPLE_TEAM_ID" \
      --password "$APPLE_APP_SPECIFIC_PASSWORD" \
      --wait >&2
  else
    return 0
  fi
  if [[ "$artifact" == *.dmg ]]; then
    xcrun stapler staple "$artifact" >/dev/null
  fi
}

create_dmg() {
  local app_bundle="$1"
  local dmg_path="$2"
  local staging
  staging="$(mktemp -d "${TMPDIR:-/tmp}/lukou-dmg.XXXXXX")"
  trap 'rm -rf "$staging"' RETURN

  cp -X -R "$app_bundle" "$staging/Lukou.app"
  ln -s /Applications "$staging/Applications"

  rm -f "$dmg_path"
  hdiutil create \
    -volname "Lukou $release_version" \
    -srcfolder "$staging" \
    -ov \
    -fs HFS+ \
    -format UDZO \
    -imagekey zlib-level=9 \
    "$dmg_path" >/dev/null

  if [ "${LUKOU_CODE_SIGN_IDENTITY:--}" != "-" ]; then
    codesign --force --timestamp --sign "$LUKOU_CODE_SIGN_IDENTITY" "$dmg_path" >/dev/null
  fi
}

artifacts=()

for arch in "${archs[@]}"; do
  echo "==> Building Lukou $release_version ($arch)" >&2
  app_out="$lukou_repo_dir/build/stage-$arch/Lukou.app"
  built_app="$("$lukou_script_dir/build-macos-app.sh" --arch "$arch" --version "$release_version" --output "$app_out")"

  zip_path="$out_dir/Lukou-$release_version-macos-$arch.zip"
  dmg_path="$out_dir/Lukou-$release_version-macos-$arch.dmg"

  echo "==> Packaging ZIP: $(basename "$zip_path")" >&2
  ditto -c -k --norsrc --noextattr --keepParent "$built_app" "$zip_path"
  notarize_if_configured "$zip_path"

  echo "==> Packaging DMG: $(basename "$dmg_path")" >&2
  create_dmg "$built_app" "$dmg_path"
  notarize_if_configured "$dmg_path"

  artifacts+=("$(basename "$dmg_path")" "$(basename "$zip_path")")

  # Refresh default build/Lukou.app when packaging host architecture
  if [ "$arch" = "$(uname -m)" ]; then
    rm -rf "$lukou_repo_dir/build/Lukou.app"
    cp -R "$built_app" "$lukou_repo_dir/build/Lukou.app"
  fi
  rm -rf "$lukou_repo_dir/build/stage-$arch"
done

# Package standalone Chromium MV3 browser extension archive
ext_zip="$out_dir/Lukou-$release_version-browser-extension.zip"
echo "==> Packaging browser extension: $(basename "$ext_zip")" >&2
(
  cd "$lukou_repo_dir/build"
  ditto -c -k --norsrc --noextattr --keepParent "browser-extension" "$ext_zip"
)
artifacts+=("$(basename "$ext_zip")")

# Generate unified SHA256SUMS.txt and per-artifact .sha256 files
(
  cd "$out_dir"
  : > SHA256SUMS.txt
  for file in "${artifacts[@]}"; do
    shasum -a 256 "$file" | tee "$file.sha256" >> SHA256SUMS.txt
  done
)

echo ""
echo "Release artifacts ready in: $out_dir"
cat "$out_dir/SHA256SUMS.txt"
