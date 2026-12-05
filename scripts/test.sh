#!/bin/bash
set -euo pipefail

lukou_script_dir="$(cd "$(dirname "$0")" && pwd)"
lukou_repo_dir="$(cd "$lukou_script_dir/.." && pwd)"

if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi

echo "==> Running LukouKit Swift tests"
swift test --package-path "$lukou_repo_dir/macos"

echo "==> Running browser extension tests"
node --test "$lukou_repo_dir/scripts/test-extension.mjs"

echo "==> All tests passed."
