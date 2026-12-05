#!/bin/bash
# Downloads and SHA-256 verifies the pinned official MetaCubeX/mihomo macOS binary.
# Usage: ./scripts/fetch-mihomo.sh [--arch arm64|x86_64]

set -euo pipefail

lukou_script_dir="$(cd "$(dirname "$0")" && pwd)"
lukou_repo_dir="$(cd "$lukou_script_dir/.." && pwd)"
lukou_version_file="$lukou_repo_dir/macos/Support/mihomo-version.env"

target_arch="${LUKOU_ARCH:-$(uname -m)}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --arch)
      target_arch="${2:-}"
      shift 2
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

# shellcheck source=/dev/null
source "$lukou_version_file"

case "$target_arch" in
  arm64)
    lukou_mihomo_arch="arm64"
    lukou_mihomo_sha256="$lukou_mihomo_arm64_sha256"
    ;;
  x86_64|amd64)
    target_arch="x86_64"
    lukou_mihomo_arch="amd64"
    lukou_mihomo_sha256="$lukou_mihomo_amd64_sha256"
    ;;
  *)
    echo "Unsupported macOS architecture: $target_arch" >&2
    exit 1
    ;;
esac

lukou_tools_dir="$lukou_repo_dir/macos/.tools"
lukou_destination="$lukou_tools_dir/mihomo-$target_arch"
lukou_marker="$lukou_tools_dir/mihomo-$target_arch.version"
lukou_expected_marker="$lukou_mihomo_version-$lukou_mihomo_arch"

mkdir -p "$lukou_tools_dir"

if [ -x "$lukou_destination" ] && [ -f "$lukou_marker" ] && [ "$(<"$lukou_marker")" = "$lukou_expected_marker" ]; then
  echo "$lukou_destination"
  exit 0
fi

lukou_asset="mihomo-darwin-$lukou_mihomo_arch-$lukou_mihomo_version.gz"
lukou_url="https://github.com/MetaCubeX/mihomo/releases/download/$lukou_mihomo_version/$lukou_asset"
lukou_download="$(mktemp "${TMPDIR:-/tmp}/lukou-mihomo.XXXXXX.gz")"
lukou_binary="$(mktemp "${TMPDIR:-/tmp}/lukou-mihomo.XXXXXX")"

cleanup() {
  rm -f "$lukou_download" "$lukou_binary"
}
trap cleanup EXIT

curl --fail --location --silent --show-error "$lukou_url" --output "$lukou_download"
lukou_actual_sha256="$(shasum -a 256 "$lukou_download" | awk '{print $1}')"
if [ "$lukou_actual_sha256" != "$lukou_mihomo_sha256" ]; then
  echo "Mihomo checksum mismatch for $lukou_asset (expected $lukou_mihomo_sha256, got $lukou_actual_sha256)" >&2
  exit 1
fi

gzip -dc "$lukou_download" > "$lukou_binary"
chmod 755 "$lukou_binary"
mv -f "$lukou_binary" "$lukou_destination"
printf '%s\n' "$lukou_expected_marker" > "$lukou_marker"

# Keep convenience symlink/copy for host architecture
if [ "$target_arch" = "$(uname -m)" ]; then
  cp -f "$lukou_destination" "$lukou_tools_dir/mihomo"
  printf '%s\n' "$lukou_expected_marker" > "$lukou_tools_dir/mihomo.version"
fi

echo "$lukou_destination"
