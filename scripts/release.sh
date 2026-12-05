#!/bin/bash
# End-to-end automated release helper: test -> build (arm64 + x86_64) -> package DMG/ZIP -> optional GitHub Release publish.
#
# Usage:
#   ./scripts/release.sh [--version X.Y.Z] [--arch arm64|x86_64|all] [--publish] [--draft]

set -euo pipefail

lukou_script_dir="$(cd "$(dirname "$0")" && pwd)"
lukou_repo_dir="$(cd "$lukou_script_dir/.." && pwd)"
info_plist="$lukou_repo_dir/macos/Support/Info.plist"

release_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$info_plist")"
target_arch="all"
publish=false
draft_flag=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --version)
      release_version="${2#v}"
      shift 2
      ;;
    --arch)
      target_arch="${2:-all}"
      shift 2
      ;;
    --publish)
      publish=true
      shift
      ;;
    --draft)
      draft_flag="--draft"
      shift
      ;;
    -h|--help)
      sed -n '2,5p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

out_dir="$lukou_repo_dir/build/release"
"$lukou_script_dir/package-macos-release.sh" --arch "$target_arch" --version "$release_version" --out-dir "$out_dir"

if [ "$publish" = true ]; then
  if ! command -v gh >/dev/null 2>&1; then
    echo "gh CLI is required for --publish (brew install gh)" >&2
    exit 1
  fi
  tag="v$release_version"
  echo "==> Publishing GitHub Release $tag"
  files=(
    "$out_dir"/Lukou-"$release_version"-*.dmg
    "$out_dir"/Lukou-"$release_version"-*.zip
    "$out_dir/SHA256SUMS.txt"
  )
  # shellcheck disable=SC2086
  gh release create "$tag" "${files[@]}" \
    --title "Lukou $tag" \
    --generate-notes \
    $draft_flag
fi
