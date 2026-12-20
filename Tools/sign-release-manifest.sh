#!/bin/bash
# [INPUT]: Sources/VoxKey/Services/Updater.swift、Tools/ReleaseManifestTool.swift 与命令行参数（build / sign / verify / dry-run / fingerprint）
# [OUTPUT]: 编译或调用本地发布清单工具；支持先无密编译（build <out>），再在最小密钥步骤直接运行预编译二进制
# [POS]: 维护者与 CI 共用的发布清单工具包装脚本，不修改主应用或暴露私钥
# [PROTOCOL]: 变更时更新此头部，然后检查 AGENTS.md
set -eu

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

if [[ "${1:-}" == "build" ]]; then
    OUT_BIN="${2:?Usage: $0 build <output-binary-path>}"
    mkdir -p "$(dirname "$OUT_BIN")"
    xcrun swiftc -swift-version 5 \
        -target "$(uname -m)-apple-macosx26.0" \
        -parse-as-library \
        "$REPO_ROOT/Sources/VoxKey/Services/Updater.swift" \
        "$REPO_ROOT/Tools/ReleaseManifestTool.swift" \
        -o "$OUT_BIN"
    exit 0
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/voxkey-manifest-tool.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

xcrun swiftc -swift-version 5 \
    -target "$(uname -m)-apple-macosx26.0" \
    -parse-as-library \
    "$REPO_ROOT/Sources/VoxKey/Services/Updater.swift" \
    "$REPO_ROOT/Tools/ReleaseManifestTool.swift" \
    -o "$TMP_DIR/ReleaseManifestTool"

"$TMP_DIR/ReleaseManifestTool" "$@"
