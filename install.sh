#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_VERSION="1.3.0"
APP_DIR="${HOME}/Applications"
APP_BUNDLE="${APP_DIR}/JumpClipboardBridge.app"
APP_CONTENTS="${APP_BUNDLE}/Contents"
APP_MACOS="${APP_CONTENTS}/MacOS"
BINARY_PATH="${APP_MACOS}/JumpClipboardBridge"
INSTALL_DIR="${HOME}/.jump_clipboard_bridge_mac"
COMPAT_SYMLINK="${INSTALL_DIR}/JumpClipboardBridge"
LAUNCH_AGENTS_DIR="${HOME}/Library/LaunchAgents"
LABEL="com.jump.clipboard-bridge-mac"
PLIST_FILE="${LAUNCH_AGENTS_DIR}/${LABEL}.plist"
LEGACY_LABEL="com.jump.clipboard-bridge"
LEGACY_PLIST="${LAUNCH_AGENTS_DIR}/${LEGACY_LABEL}.plist"
LOG_DIR="${HOME}/Library/Logs/JumpClipboardBridge"
LOG_FILE="${LOG_DIR}/daemon.log"
ERR_FILE="${LOG_DIR}/daemon.err.log"

MODE=""
BIDIRECTIONAL=false
MENUBAR=false
VERBOSE=false
MAX_IMAGE_MB="8"
VIEWER_BUNDLE_ID="com.p5sys.jump.mac.viewer"
USE_PREBUILT=false

usage() {
    cat <<'EOF'
Jump Desktop Mac <-> Mac 剪贴板图片同步安装脚本

用法:
  ./install.sh <client|host|both> [选项]

角色说明:
  client   本地控制端 Mac（运行 Jump Desktop 的那台 Mac）
           - 切入 Jump Desktop 时自动发送本地图片（兼容远程 Mac 与远程 Windows）
           - 切出 Jump Desktop 或发送窗口结束后无损恢复本地原始剪贴板
           - 自动接收远程 Mac 回传的图片

  host     远程被控端 Mac（被 Jump Desktop 远程连接的那台 Mac）
           - 默认安全模式：自动接收并解码本地 Mac 发来的图片（对远程 Mac 本机复制零干扰）
           - 加 --bidirectional 可开启「远程 Mac -> 本地 Mac」自动回传（建议授权辅助功能启用本机 Cmd+V 防粘出 Base64 保护）

  both     双角色模式（两台 Mac 会互相远程控制时适用）
           - Jump Desktop 在前台时当 client，不在前台时当 host 接收

常用选项:
  --bidirectional           开启「远程 -> 本地」自动回传（仅 host / both 生效）
  --menubar                 启用顶部菜单栏状态图标（可随时一键推送/暂停/切换双向/授权粘贴保护）
  --max-image-mb <N>        单图最大传输体积 MB（默认 8，超出自动压缩）
  --viewer-bundle-id <id>   自定义远程桌面客户端 Bundle ID 前缀（默认 com.p5sys.jump.mac.viewer）
  --prebuilt                直接安装 ./bin/JumpClipboardBridge 预编译文件（远程 Mac 无 Xcode CLT 时适用）
  --verbose                 输出详细调试日志

示例:
  # 1. 本地 Mac（控制端）
  ./install.sh client --menubar

  # 2. 远程 Mac（被控端，单向接收，零干扰免辅助功能权限）
  ./install.sh host --menubar

  # 3. 远程 Mac（被控端，自动双向同步 + 菜单栏快捷图标 + Cmd+V 防 Base64 保护）
  ./install.sh host --bidirectional --menubar
EOF
}

if [[ $# -eq 0 ]]; then
    usage
    exit 1
fi

while [[ $# -gt 0 ]]; do
    case "$1" in
        client|host|both)
            MODE="$1"
            shift
            ;;
        --bidirectional)
            BIDIRECTIONAL=true
            shift
            ;;
        --menubar)
            MENUBAR=true
            shift
            ;;
        --verbose)
            VERBOSE=true
            shift
            ;;
        --prebuilt)
            USE_PREBUILT=true
            shift
            ;;
        --max-image-mb)
            MAX_IMAGE_MB="$2"
            shift 2
            ;;
        --viewer-bundle-id)
            VIEWER_BUNDLE_ID="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "未知参数: ${1}" >&2
            echo ""
            usage
            exit 2
            ;;
    esac
done

if [[ -z "${MODE}" ]]; then
    echo "错误: 请先指定角色 client、host 或 both。" >&2
    exit 2
fi

echo "=== Jump Desktop Clipboard Bridge (Mac <-> Mac) v${APP_VERSION} 安装程序 ==="
echo "安装角色: ${MODE} | 自动双向回传: ${BIDIRECTIONAL} | 菜单栏图标: ${MENUBAR}"

mkdir -p "${APP_MACOS}" "${INSTALL_DIR}" "${LAUNCH_AGENTS_DIR}" "${LOG_DIR}"

PREBUILT_CANDIDATE="${SCRIPT_DIR}/bin/JumpClipboardBridge"
if [[ "${USE_PREBUILT}" == "true" ]]; then
    if [[ ! -x "${PREBUILT_CANDIDATE}" ]]; then
        echo "错误: 未找到预编译二进制 ${PREBUILT_CANDIDATE}，请先在有 swiftc 的 Mac 上运行 ./build.sh --universal。" >&2
        exit 1
    fi
    cp "${PREBUILT_CANDIDATE}" "${BINARY_PATH}"
    chmod +x "${BINARY_PATH}"
    echo "已复制预编译二进制到: ${BINARY_PATH}"
elif swiftc --version >/dev/null 2>&1 || arch -arm64 swiftc --version >/dev/null 2>&1; then
    "${SCRIPT_DIR}/build.sh" -o "${BINARY_PATH}"
elif [[ -x "${PREBUILT_CANDIDATE}" ]]; then
    echo "当前 Mac 未安装 swiftc，自动改用随附预编译二进制: ${PREBUILT_CANDIDATE}"
    cp "${PREBUILT_CANDIDATE}" "${BINARY_PATH}"
    chmod +x "${BINARY_PATH}"
else
    echo "错误: 未检测到 swiftc，也没有找到预编译二进制 ${PREBUILT_CANDIDATE}。" >&2
    echo "请运行 xcode-select --install，或在另一台 Mac 上执行 ./build.sh --universal 后连同 bin/ 目录一起拷贝过来。" >&2
    exit 1
fi

# Package as a proper macOS .app bundle so TCC (Accessibility) recognizes a clean named app.
cat <<EOF > "${APP_CONTENTS}/Info.plist"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>JumpClipboardBridge</string>
    <key>CFBundleExecutable</key>
    <string>JumpClipboardBridge</string>
    <key>CFBundleIdentifier</key>
    <string>${LABEL}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>JumpClipboardBridge</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${APP_VERSION}</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
</dict>
</plist>
EOF

codesign --force --deep --sign - --identifier "${LABEL}" "${APP_BUNDLE}" >/dev/null 2>&1 || true

# Maintain legacy CLI wrapper so existing scripts/commands keep working AND preserve .app Bundle identity for TCC.
rm -f "${COMPAT_SYMLINK}"
cat <<EOF > "${COMPAT_SYMLINK}"
#!/bin/sh
exec "${BINARY_PATH}" "\$@"
EOF
chmod +x "${COMPAT_SYMLINK}"

# Prevent conflict with the original macOS->Windows bridge daemon if installed on the same Mac.
if [[ -f "${LEGACY_PLIST}" ]]; then
    echo "检测到旧版原工具 LaunchAgent (${LEGACY_PLIST})，正在停用并备份以免两个守护进程冲突..."
    launchctl bootout "gui/$(id -u)/${LEGACY_LABEL}" 2>/dev/null || launchctl unload "${LEGACY_PLIST}" 2>/dev/null || true
    mv -f "${LEGACY_PLIST}" "${LEGACY_PLIST}.disabled.$(date +%Y%m%d%H%M%S)"
fi

PROGRAM_ARGS_XML="        <string>${BINARY_PATH}</string>
        <string>run</string>
        <string>--mode</string>
        <string>${MODE}</string>
        <string>--max-image-mb</string>
        <string>${MAX_IMAGE_MB}</string>
        <string>--viewer-bundle-id</string>
        <string>${VIEWER_BUNDLE_ID}</string>
        <string>--log-file</string>
        <string>${LOG_FILE}</string>"

if [[ "${BIDIRECTIONAL}" == "true" ]]; then
    PROGRAM_ARGS_XML="${PROGRAM_ARGS_XML}
        <string>--bidirectional</string>"
fi

if [[ "${MENUBAR}" == "true" ]]; then
    PROGRAM_ARGS_XML="${PROGRAM_ARGS_XML}
        <string>--menubar</string>"
fi

if [[ "${VERBOSE}" == "true" ]]; then
    PROGRAM_ARGS_XML="${PROGRAM_ARGS_XML}
        <string>--verbose</string>"
fi

cat <<EOF > "${PLIST_FILE}"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${LABEL}</string>
    <key>ProgramArguments</key>
    <array>
${PROGRAM_ARGS_XML}
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>StandardOutPath</key>
    <string>/dev/null</string>
    <key>StandardErrorPath</key>
    <string>${ERR_FILE}</string>
    <key>ProcessType</key>
    <string>Interactive</string>
</dict>
</plist>
EOF

echo "正在重新加载 LaunchAgent (${LABEL})..."
USER_DOMAIN="gui/$(id -u)"
launchctl bootout "${USER_DOMAIN}/${LABEL}" 2>/dev/null || launchctl unload "${PLIST_FILE}" 2>/dev/null || true

# Wait for launchd to finish asynchronous teardown of the previous process before bootstrapping.
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    if ! launchctl print "${USER_DOMAIN}/${LABEL}" >/dev/null 2>&1; then
        break
    fi
    sleep 0.15
done

LOADED=false
for _ in 1 2 3 4 5; do
    if launchctl bootstrap "${USER_DOMAIN}" "${PLIST_FILE}" 2>/dev/null; then
        LOADED=true
        break
    fi
    sleep 0.3
done

if [[ "${LOADED}" != "true" ]]; then
    if launchctl load "${PLIST_FILE}" 2>/dev/null; then
        LOADED=true
    fi
fi

if [[ "${LOADED}" != "true" ]]; then
    echo "错误: LaunchAgent 加载失败，请执行 launchctl bootstrap \"${USER_DOMAIN}\" \"${PLIST_FILE}\" 查看详情。" >&2
    exit 1
fi

sleep 0.6
if ! launchctl print "${USER_DOMAIN}/${LABEL}" >/dev/null 2>&1; then
    echo "错误: LaunchAgent 启动后未能保持运行，请检查日志: ${ERR_FILE}" >&2
    exit 1
fi

echo ""
echo "安装完成！"
echo "  应用路径:   ${APP_BUNDLE}"
echo "  兼容入口:   ${COMPAT_SYMLINK}"
echo "  LaunchAgent: ${PLIST_FILE}"
echo "  运行日志:   ${LOG_FILE}"

if [[ "${BIDIRECTIONAL}" == "true" && ( "${MODE}" == "host" || "${MODE}" == "both" ) ]]; then
    echo ""
    if "${BINARY_PATH}" check-accessibility >/dev/null 2>&1; then
        echo "✓ 本机 Cmd+V 防粘出 Base64 保护（辅助功能）已生效！"
    else
        echo "⚠️  重要提示（防止被控端本机按 Cmd+V 时把 Base64 文本一起粘出）："
        echo "   请点击顶部菜单栏图标 ->「开启本机 Cmd+V 防 Base64 保护（点此授权）」"
        echo "   或执行以下命令打开授权页，勾选 ${APP_BUNDLE}："
        echo "     ${COMPAT_SYMLINK} request-accessibility"
        echo "   （授权后 2.5 秒内自动生效，无需重启；若重装升级后开关仍显示开启但未生效，先关再开一次即可。）"
    fi
fi

echo ""
echo "常用排查与快捷命令:"
echo "  查看状态:   ${COMPAT_SYMLINK} inspect"
echo "  手动推送:   ${COMPAT_SYMLINK} push"
echo "  实时日志:   tail -f \"${LOG_FILE}\""
echo "  卸载服务:   ${SCRIPT_DIR}/uninstall.sh"
