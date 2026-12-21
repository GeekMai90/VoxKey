#!/bin/bash
set -eu

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/voxkey-verify.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT
echo "==> 1. Compiling and running Updater regression tests in $TMP_DIR"
xcrun swiftc -swift-version 5 \
    -target "$(uname -m)-apple-macosx26.0" \
    -parse-as-library \
    "$REPO_ROOT/Sources/VoxKey/Services/Updater.swift" \
    "$REPO_ROOT/Tests/UpdaterTests.swift" \
    -o "$TMP_DIR/UpdaterTests"
codesign --force --sign - "$TMP_DIR/UpdaterTests"
"$TMP_DIR/UpdaterTests"

echo "==> 2. Running VoxKeyKit Swift Package unit tests"
swift test --package-path "$REPO_ROOT/Packages/VoxKeyKit"
