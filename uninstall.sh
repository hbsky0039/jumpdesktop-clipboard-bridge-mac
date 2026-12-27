#!/bin/bash
set -euo pipefail

APP_BUNDLE="${HOME}/Applications/JumpClipboardBridge.app"
INSTALL_DIR="${HOME}/.jump_clipboard_bridge_mac"
LABEL="com.jump.clipboard-bridge-mac"
PLIST_FILE="${HOME}/Library/LaunchAgents/${LABEL}.plist"
USER_DOMAIN="gui/$(id -u)"

echo "=== 卸载 Jump Desktop Clipboard Bridge (Mac <-> Mac) ==="

if [[ -f "${PLIST_FILE}" ]]; then
    launchctl bootout "${USER_DOMAIN}/${LABEL}" 2>/dev/null || launchctl unload "${PLIST_FILE}" 2>/dev/null || true
    rm -f "${PLIST_FILE}"
    echo "已移除 LaunchAgent: ${PLIST_FILE}"
else
    launchctl bootout "${USER_DOMAIN}/${LABEL}" 2>/dev/null || true
    echo "未找到 LaunchAgent 文件，已跳过。"
fi

if [[ -d "${APP_BUNDLE}" ]]; then
    rm -rf "${APP_BUNDLE}"
    echo "已删除应用包: ${APP_BUNDLE}"
fi

if [[ -d "${INSTALL_DIR}" ]]; then
    rm -rf "${INSTALL_DIR}"
    echo "已删除安装目录: ${INSTALL_DIR}"
fi

echo "卸载完成。（日志目录 ~/Library/Logs/JumpClipboardBridge 如不再需要可手动删除。）"
