# Jump Desktop Clipboard Bridge（macOS <-> macOS）

为 **Jump Desktop** 提供 **macOS 到 macOS** 的剪贴板图片同步桥接工具（同时 100% 协议兼容原版 macOS -> Windows 的 `sync_clipboard.ps1` 与旧版 `ClipboardBridge`）。

## 为什么需要它？

Jump Desktop 的 Fluid 协议在 macOS <-> macOS 之间默认**只自动同步文本**，不会直接同步剪贴板里的截图或图片。

本工具沿用并升级了「Base64 文本载荷 + ACK 确认恢复」思路，用纯 Swift（零第三方依赖、无需辅助功能权限）在两台 Mac 上完成低延迟、无损图片同步：

1. **发送端**：切入 Jump Desktop 时，将当前剪贴板图片编码为 `CLIPBOARD_IMAGE_BASE64:<id>:<base64>` 附加到文本通道，同时保留原图片格式。
2. **Jump Desktop Fluid**：自动将该文本高速同步到对端 Mac。
3. **接收端**：检测到载荷后解码还原为原生图片（同时写入 **PNG + TIFF** 双格式并保留 Retina DPI），立即回发 `CLIPBOARD_IMAGE_ACK:<id>` 并短暂保持后把纯图片写入剪贴板。
4. **发送端收到 ACK 或切出 Jump Desktop**：立即**无损恢复**发送端原本完整的剪贴板内容（不残留 Base64 文本，也不破坏原有的 PNG / 自定义剪贴板类型）。

## 相比原版（macOS -> Windows）的主要增强

- **原生 macOS 接收端（Host）**：替代 Windows 的 `sync_clipboard.ps1`，用 Swift + ImageIO 直接解码，同步耗时从 ~3.5s 降至 **~0.5s**。
- **支持单向与双向同步**：
  - 默认 `host` 模式只负责**本地 Mac -> 远程 Mac**（零干扰远程 Mac 日常本地复制粘贴）。
  - 加 `--bidirectional` 可开启**远程 Mac -> 本地 Mac** 自动回传，内置 SHA-256 内容指纹防乒乓死循环与 1.6s 超时自动恢复机制。
  - 随时可用 `push` 命令或菜单栏按钮手动单次把远程图片推回本地。
- **修复原版多处兼容问题**：
  - 支持**仅 PNG（无 TIFF）**剪贴板来源（如 Snipaste、PixPin、Chrome、Figma、Electron 应用），直接透传原 PNG，不重复转码。
  - **Retina 2x DPI 保留**：PNG 与 TIFF 均保留 144 DPI 信息，粘贴到备忘录 / 邮件 / Keynote 不会放大一倍。
  - **无损恢复剪贴板**：记录发送前的完整 `NSPasteboardItem` 快照，恢复时不丢失透明通道与扩展类型。
  - **防误触发过滤**：自动跳过 Finder 非图片文件复制（避免把 PDF/文件夹图标当图片桥接）以及 Excel/Numbers 富文本表格复制。
  - **大图保护**：默认单图上限 8 MB，超出后自动尝试 JPEG 或平滑缩放降级，防止 5K 全屏截图拖慢剪贴板同步。
  - **通用二进制（Universal Binary）**：支持提前编译 `arm64 + x86_64`，远程 Mac 即使没装 Xcode Command Line Tools 也能直接安装运行。

---

## 快速安装

### 1. 本地 Mac（控制端：运行 Jump Desktop 的电脑）

在本目录执行：

```bash
chmod +x build.sh install.sh uninstall.sh
./install.sh client
```

> 说明：
> - 如果这台 Mac 之前安装过原版 `com.jump.clipboard-bridge`，安装脚本会自动停用并备份旧的 LaunchAgent，避免两个守护进程抢占剪贴板。
> - 如果你还同时连接 Windows 远程电脑，新版的 `client` 与原版 Windows `sync_clipboard.ps1` **完全兼容**，不需要切换回旧版。
> - 如希望顶部菜单栏显示轻量状态图标（可随时暂停 / 查看收发次数 / 手动推送），可加 `--menubar`：
>   ```bash
>   ./install.sh client --menubar
>   ```

### 2. 远程 Mac（被控端：运行 Jump Desktop Connect 的电脑）

将本目录拷贝到远程 Mac（如果远程 Mac 没有安装 Xcode Command Line Tools，可先在本地 Mac 执行 `./build.sh --universal`，再把整个目录含 `bin/JumpClipboardBridge` 一起拷过去）。

**方式 A：单向同步（本地 Mac -> 远程 Mac，推荐默认，对远程 Mac 本机复制零干扰）**

```bash
./install.sh host
```

**方式 B：自动双向同步（本地 Mac <-> 远程 Mac 互传截图）**

```bash
./install.sh host --bidirectional
```

> 可同时加上 `--menubar`，随时在远程 Mac 顶部菜单栏一键开关「自动双向回传」或点击「立即发送当前剪贴板图片」：
> ```bash
> ./install.sh host --bidirectional --menubar
> ```

**方式 C：两台 Mac 互控（`both` 模式）**

如果 A 和 B 会互相远程控制，两台 Mac 都可执行：

```bash
./install.sh both
# 或开启双向自动回传：
./install.sh both --bidirectional --menubar
```

---

## 使用方式

1. **本地 Mac -> 远程 Mac**：
   - 在本地 Mac 截图或复制图片（`Cmd + Ctrl + Shift + 4`、Snipaste、PixPin、微信、浏览器等）。
   - 切到 **Jump Desktop** 窗口（稍等约 0.5 秒同步完成）。
   - 在远程 Mac 任意应用中按 `Cmd + V` 粘贴即可。
2. **远程 Mac -> 本地 Mac**：
   - 如果远程 Mac 安装了 `--bidirectional`：直接在远程 Mac 截图/复制图片，切回本地 Mac 应用按 `Cmd + V` 即可。
   - 如果远程 Mac 用的是默认单向模式：在需要把远程图片发回本地时，点击菜单栏「立即发送当前剪贴板图片」，或在远程 Mac 终端 / Raycast / 快捷指令中执行：
     ```bash
     ~/.jump_clipboard_bridge_mac/JumpClipboardBridge push
     ```

---

## 常用维护与排查

```bash
# 查看后台进程状态、当前剪贴板类型与前台应用
~/.jump_clipboard_bridge_mac/JumpClipboardBridge inspect

# 实时查看日志（支持 5 MB 自动轮转）
tail -f ~/Library/Logs/JumpClipboardBridge/daemon.log

# 运行内置隔离端到端自测（不修改系统主剪贴板）
~/.jump_clipboard_bridge_mac/JumpClipboardBridge self-test

# 卸载服务与安装目录
./uninstall.sh
```

### 常见问题

1. **使用 VNC 协议而非 Fluid 时无法自动回传？**
   - 建议在 Jump Desktop 中使用 **Fluid** 连接 macOS（连接流畅且原生自动双向同步剪贴板文本）。
   - 若使用传统 VNC，Jump Desktop 默认不自动拉取远端剪贴板，需手动点击菜单 `Remote -> Get Pasteboard`。
2. **新版 macOS 弹出「是否允许从其他 App 粘贴」提示？**
   - 请选择**允许**，或前往 `系统设置 -> 隐私与安全性 -> 从其他 App 粘贴` 中放行。
3. **只想保留旧版原工具的本地端，只装远程 Mac 接收端？**
   - 可以！协议完全兼容，只需在远程 Mac 上执行 `./install.sh host` 即可与本地原版 `ClipboardBridge` 互通（但升级本地端到新版可获得仅 PNG 支持、无损恢复与双向接收能力）。
4. **单张 5K/6K 截图超过 8 MB 怎么办？**
   - 默认超过 8 MB 时会自动尝试高质量 JPEG 或等比缩放降级；也可在安装时调大上限，例如 `./install.sh client --max-image-mb 16`。
