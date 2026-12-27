#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
OUT_PATH="${SCRIPT_DIR}/bin/JumpClipboardBridge"
UNIVERSAL=false
MIN_MACOS="13.0"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --universal)
            UNIVERSAL=true
            shift
            ;;
        -o|--output)
            OUT_PATH="$2"
            shift 2
            ;;
        --min-macos)
            MIN_MACOS="$2"
            shift 2
            ;;
        -h|--help)
            echo "用法: ./build.sh [--universal] [-o <输出路径>] [--min-macos 13.0]"
            exit 0
            ;;
        *)
            echo "未知参数: ${1}" >&2
            exit 2
            ;;
    esac
done

ARCH_PREFIX=()
if swiftc --version >/dev/null 2>&1; then
    ARCH_PREFIX=()
elif arch -arm64 swiftc --version >/dev/null 2>&1; then
    ARCH_PREFIX=(arch -arm64)
else
    echo "错误: 未检测到可用的 swiftc，请先运行 xcode-select --install。" >&2
    exit 1
fi

run_tool() {
    if [[ ${#ARCH_PREFIX[@]} -gt 0 ]]; then
        "${ARCH_PREFIX[@]}" "$@"
    else
        "$@"
    fi
}

SOURCES=(
    "${SCRIPT_DIR}/Sources/Protocol.swift"
    "${SCRIPT_DIR}/Sources/PasteboardAdapter.swift"
    "${SCRIPT_DIR}/Sources/LocalPasteGuard.swift"
    "${SCRIPT_DIR}/Sources/ClipboardBridgeEngine.swift"
    "${SCRIPT_DIR}/Sources/MenuBarController.swift"
    "${SCRIPT_DIR}/Sources/SelfTest.swift"
    "${SCRIPT_DIR}/Sources/main.swift"
)

mkdir -p "$(dirname "${OUT_PATH}")"

if [[ "${UNIVERSAL}" == "true" ]]; then
    TMP_DIR="$(mktemp -d)"
    trap 'rm -rf "${TMP_DIR}"' EXIT
    echo "正在编译通用二进制 (arm64 + x86_64, macOS ${MIN_MACOS}+)..."
    run_tool swiftc -O -target "arm64-apple-macosx${MIN_MACOS}" "${SOURCES[@]}" -o "${TMP_DIR}/JumpClipboardBridge-arm64"
    run_tool swiftc -O -target "x86_64-apple-macosx${MIN_MACOS}" "${SOURCES[@]}" -o "${TMP_DIR}/JumpClipboardBridge-x86_64"
    run_tool lipo -create \
        "${TMP_DIR}/JumpClipboardBridge-arm64" \
        "${TMP_DIR}/JumpClipboardBridge-x86_64" \
        -output "${OUT_PATH}"
else
    echo "正在编译当前架构二进制..."
    run_tool swiftc -O "${SOURCES[@]}" -o "${OUT_PATH}"
fi

chmod +x "${OUT_PATH}"
echo "编译完成: ${OUT_PATH}"
file "${OUT_PATH}"
