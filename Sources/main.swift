import Cocoa
import Foundation

private let manualPushNotificationName = Notification.Name("com.jump.clipboard-bridge-mac.manual-push")
private let runtimePidFilePath = (NSHomeDirectory() as NSString)
    .appendingPathComponent(".jump_clipboard_bridge_mac/daemon.pid")

private func printUsage() {
    let text = """
    Jump Desktop Clipboard Bridge for macOS <-> macOS (v\(BridgeProtocol.version))

    用法:
      JumpClipboardBridge run [选项]            启动常驻剪贴板同步守护进程
      JumpClipboardBridge push [选项]           手动将当前剪贴板图片发送给对端（单次触发）
      JumpClipboardBridge inspect               检查当前剪贴板类型、前台应用、权限与运行状态
      JumpClipboardBridge check-accessibility   检查是否已授予辅助功能权限（返回码 0=已授权 1=未授权）
      JumpClipboardBridge request-accessibility 弹出系统授权提示并打开辅助功能设置页
      JumpClipboardBridge self-test             运行内置隔离端到端自测（不修改系统主剪贴板）
      JumpClipboardBridge --version             显示版本号

    run 选项:
      --mode <client|host|both>   运行角色（默认: both）
                                    client: 本地控制端 Mac（Jump Desktop 前台时发出 + 自动接收远端回传）
                                    host:   远程被控端 Mac（自动接收并解码；配合 --bidirectional 可自动回传）
                                    both:   双角色（控制别人时当 client，被控时当 host）
      --bidirectional             在 host/both 模式下开启「远程 Mac -> 本地 Mac」自动回传
      --menubar                   在 macOS 菜单栏显示轻量状态图标（无 Dock 图标）
      --viewer-bundle-id <prefix> 指定远程桌面客户端 Bundle ID 前缀（默认: \(BridgeProtocol.defaultViewerBundlePrefix)）
      --max-image-mb <N>          单张图片最大传输体积 MB（默认: 8，超出自动压缩/降级）
      --poll-ms <ms>              剪贴板轮询间隔毫秒（默认: 150）
      --restore-delay-ms <ms>     发送后自动恢复本地纯图片剪贴板的窗口毫秒（默认: client 8000 / host 6000）
      --send-ack                  [兼容旧版] 接收端写入图片前回发 ACK 文本（默认关闭，防止快按 Cmd+V 粘出 ACK）
      --mark-payload-transient    给外发 Base64 载荷附加 TransientType（默认关闭，避免被同步通道忽略）
      --no-restore-transient      恢复本地剪贴板时不附加 TransientType
      --ack-hold-ms <ms>          [仅 --send-ack 生效] ACK 保持窗口毫秒（默认: 350）
      --log-file <path>           同时写入日志文件
      --verbose                   输出详细调试日志

    push 选项:
      --restore-delay-ms <ms>     独立模式下发送后自动恢复剪贴板的等待毫秒（默认: 6000）
      --max-image-mb <N>          最大图片体积 MB（默认: 8）
    """
    print(text)
}

private func parseConfig(from args: [String]) -> BridgeConfig? {
    var config = BridgeConfig()
    var i = 0
    while i < args.count {
        let arg = args[i]
        switch arg {
        case "--mode":
            guard i + 1 < args.count, let mode = BridgeMode(rawValue: args[i + 1].lowercased()) else {
                fputs("错误: --mode 必须是 client、host 或 both\n", stderr)
                return nil
            }
            config.mode = mode
            i += 2
        case "--bidirectional":
            config.bidirectional = true
            i += 1
        case "--menubar":
            config.menubar = true
            i += 1
        case "--verbose":
            config.verbose = true
            i += 1
        case "--send-ack":
            config.sendAck = true
            i += 1
        case "--mark-payload-transient":
            config.markPayloadTransient = true
            i += 1
        case "--no-restore-transient", "--no-transient-markers":
            config.markPayloadTransient = false
            config.markRestoreTransient = false
            i += 1
        case "--viewer-bundle-id":
            guard i + 1 < args.count else { return nil }
            config.viewerBundlePrefix = args[i + 1]
            i += 2
        case "--max-image-mb":
            guard i + 1 < args.count, let mb = Double(args[i + 1]), mb > 0 else {
                fputs("错误: --max-image-mb 需要大于 0 的数字\n", stderr)
                return nil
            }
            config.maxImageBytes = Int(mb * 1024.0 * 1024.0)
            i += 2
        case "--poll-ms":
            guard i + 1 < args.count, let ms = Double(args[i + 1]), ms >= 30 else {
                fputs("错误: --poll-ms 需要 >= 30 的数字\n", stderr)
                return nil
            }
            config.pollIntervalSeconds = ms / 1000.0
            i += 2
        case "--ack-hold-ms":
            guard i + 1 < args.count, let ms = Double(args[i + 1]), ms >= 100 else {
                fputs("错误: --ack-hold-ms 需要 >= 100 的数字\n", stderr)
                return nil
            }
            config.ackHoldSeconds = ms / 1000.0
            i += 2
        case "--restore-delay-ms", "--ack-timeout-ms":
            guard i + 1 < args.count, let ms = Double(args[i + 1]), ms >= 300 else {
                fputs("错误: \(arg) 需要 >= 300 的数字\n", stderr)
                return nil
            }
            let seconds = ms / 1000.0
            config.clientRestoreDelaySeconds = seconds
            config.hostRestoreDelaySeconds = seconds
            i += 2
        case "--log-file":
            guard i + 1 < args.count else { return nil }
            config.logFilePath = args[i + 1]
            i += 2
        default:
            fputs("未知参数: \(arg)\n", stderr)
            return nil
        }
    }
    return config
}

private func isDaemonRunning() -> pid_t? {
    guard let content = try? String(contentsOfFile: runtimePidFilePath, encoding: .utf8),
          let pid = Int32(content.trimmingCharacters(in: .whitespacesAndNewlines)),
          pid > 0 else {
        return nil
    }
    if kill(pid, 0) == 0 {
        return pid
    }
    return nil
}

private func writePidFile() {
    let url = URL(fileURLWithPath: runtimePidFilePath)
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? "\(ProcessInfo.processInfo.processIdentifier)\n".write(to: url, atomically: true, encoding: .utf8)
}

private func removePidFileIfOwned() {
    guard let content = try? String(contentsOfFile: runtimePidFilePath, encoding: .utf8),
          let pid = Int32(content.trimmingCharacters(in: .whitespacesAndNewlines)),
          pid == ProcessInfo.processInfo.processIdentifier else {
        return
    }
    try? FileManager.default.removeItem(atPath: runtimePidFilePath)
}

final class DaemonRunner: NSObject {
    let engine: ClipboardBridgeEngine
    private let config: BridgeConfig
    private let logger: BridgeLogger
    private var pollTimer: Timer?
    private var pasteGuard: LocalPasteGuard?
    private var menuBarController: MenuBarController?
    private var sigIntSource: DispatchSourceSignal?
    private var sigTermSource: DispatchSourceSignal?

    init(config: BridgeConfig) {
        self.config = config
        self.logger = BridgeLogger(verbose: config.verbose, filePath: config.logFilePath)
        self.engine = ClipboardBridgeEngine(config: config, logger: logger)
        super.init()
    }

    func start() {
        writePidFile()
        installSignalHandlers()

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(activeAppDidChange),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )

        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleManualPushNotification),
            name: manualPushNotificationName,
            object: nil
        )

        let timer = Timer(timeInterval: config.pollIntervalSeconds, repeats: true) { [weak self] _ in
            self?.engine.pollClipboard()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.pollTimer = timer

        if config.mode == .host || config.mode == .both {
            let guardObj = LocalPasteGuard(logger: logger)
            guardObj.onBeforeLocalPaste = { [weak self] in
                _ = self?.engine.prepareForLocalPaste()
            }
            guardObj.onStateChange = { [weak self] active in
                self?.engine.setPasteGuardActive(active)
            }
            self.pasteGuard = guardObj
            guardObj.start(warnIfUntrusted: config.bidirectional)
        }

        logger.info(
            "JumpClipboardBridge v\(BridgeProtocol.version) 已启动 | mode=\(config.mode.rawValue) | bidirectional=\(config.bidirectional) | menubar=\(config.menubar) | pasteGuard=\(pasteGuard?.isActive ?? false) | maxImageMB=\(config.maxImageBytes / (1024 * 1024))"
        )

        DispatchQueue.main.async { [weak self] in
            self?.engine.processClipboard(reason: "startup")
        }

        if config.menubar {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            menuBarController = MenuBarController(
                engine: engine,
                logFilePath: config.logFilePath,
                onRequestPasteGuardPermission: { [weak self] in
                    self?.pasteGuard?.requestPermissionAndOpenSettings()
                }
            )
            app.run()
            pasteGuard?.stop()
            removePidFileIfOwned()
        } else {
            CFRunLoopRun()
            pasteGuard?.stop()
            removePidFileIfOwned()
        }
    }

    @objc private func activeAppDidChange(_ notification: Notification) {
        engine.handleActiveAppChanged()
    }

    @objc private func handleManualPushNotification(_ notification: Notification) {
        logger.info("收到手动推送指令，正在发送当前剪贴板图片...")
        _ = engine.pushCurrentClipboardImage()
    }

    private func installSignalHandlers() {
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)

        let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSource.setEventHandler { [weak self] in
            self?.shutdown(signalName: "SIGINT")
        }
        intSource.resume()
        self.sigIntSource = intSource

        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSource.setEventHandler { [weak self] in
            self?.shutdown(signalName: "SIGTERM")
        }
        termSource.resume()
        self.sigTermSource = termSource
    }

    private func shutdown(signalName: String) {
        logger.info("收到 \(signalName)，正在安全退出...")
        pasteGuard?.stop()
        engine.setPaused(true)
        pollTimer?.invalidate()
        removePidFileIfOwned()
        if config.menubar {
            NSApp.terminate(nil)
        } else {
            CFRunLoopStop(CFRunLoopGetMain())
        }
    }
}

private func runManualPush(args: [String]) -> Int32 {
    guard var config = parseConfig(from: args) else { return 2 }
    if args.firstIndex(of: "--restore-delay-ms") == nil && args.firstIndex(of: "--ack-timeout-ms") == nil {
        config.hostRestoreDelaySeconds = 6.0
    }

    if let daemonPid = isDaemonRunning() {
        DistributedNotificationCenter.default().postNotificationName(
            manualPushNotificationName,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        print("已通知后台守护进程 (PID \(daemonPid)) 立即推送当前剪贴板图片。")
        return 0
    }

    let logger = BridgeLogger(verbose: true)
    let engine = ClipboardBridgeEngine(config: config, logger: logger)
    guard engine.pushCurrentClipboardImage(timeoutSeconds: config.hostRestoreDelaySeconds) else {
        fputs("当前剪贴板没有可发送的图片。\n", stderr)
        return 1
    }

    let deadline = Date().addingTimeInterval(config.hostRestoreDelaySeconds + 0.3)
    while Date() < deadline {
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        engine.pollClipboard()
        if engine.lastEvent.contains("已确认 ACK") {
            print("对端已确认接收，本地剪贴板已恢复。")
            return 0
        }
    }

    print("已完成推送窗口并恢复本地剪贴板。")
    return 0
}

private func runInspect() -> Int32 {
    let pb = SystemPasteboardAdapter()
    let frontApp = NSWorkspace.shared.frontmostApplication
    let trusted = LocalPasteGuard.isAccessibilityTrusted(prompt: false)
    print("JumpClipboardBridge v\(BridgeProtocol.version)")
    print("应用路径: \(Bundle.main.bundlePath)")
    print("后台守护进程: \(isDaemonRunning().map { "运行中 (PID \($0))" } ?? "未运行")")
    print("辅助功能权限 (本机 Cmd+V 防 Base64 保护): \(trusted ? "已授权" : "未授权")")
    print("当前前台应用: \(frontApp?.localizedName ?? "未知") (\(frontApp?.bundleIdentifier ?? "nil"))")
    print("剪贴板 changeCount: \(pb.changeCount)")
    print("剪贴板类型 (\(pb.types.count)): \(pb.types.map(\.rawValue).joined(separator: ", "))")
    print("可桥接图片判定: \(ImageCodec.isBridgeableImage(types: pb.types, pasteboard: pb))")
    if pb.types.contains(.string), let text = pb.string(forType: .string) {
        switch BridgeProtocol.parse(text) {
        case .acknowledgement(let id):
            print("文本内容: 桥接 ACK (id=\(id))")
        case .payload(let id, let b64):
            print("文本内容: 桥接图片载荷 (id=\(id), base64Chars=\(b64.count))")
        case .legacyPayload(let b64):
            print("文本内容: 旧格式桥接图片载荷 (base64Chars=\(b64.count))")
        case .plainText:
            print("文本内容: 普通文本 (\(text.count) 字符)")
        }
    }
    return 0
}

private func runCheckAccessibility() -> Int32 {
    let trusted = LocalPasteGuard.isAccessibilityTrusted(prompt: false)
    print(trusted ? "辅助功能权限: 已授权" : "辅助功能权限: 未授权")
    return trusted ? 0 : 1
}

private func runRequestAccessibility() -> Int32 {
    let trusted = LocalPasteGuard.isAccessibilityTrusted(prompt: true)
    if trusted {
        print("辅助功能权限已授权。")
        return 0
    }
    LocalPasteGuard.openAccessibilitySettings()
    print("已打开「系统设置 -> 隐私与安全性 -> 辅助功能」，请勾选 JumpClipboardBridge（位于 ~/Applications/JumpClipboardBridge.app）。")
    return 1
}

var activeDaemonRunner: DaemonRunner?

func entryMain() {
    let allArgs = Array(CommandLine.arguments.dropFirst())
    guard let command = allArgs.first else {
        printUsage()
        exit(0)
    }

    let rest = Array(allArgs.dropFirst())
    switch command {
    case "run":
        guard let config = parseConfig(from: rest) else {
            exit(2)
        }
        let runner = DaemonRunner(config: config)
        activeDaemonRunner = runner
        runner.start()
        exit(0)
    case "push":
        exit(runManualPush(args: rest))
    case "inspect":
        exit(runInspect())
    case "check-accessibility":
        exit(runCheckAccessibility())
    case "request-accessibility":
        exit(runRequestAccessibility())
    case "self-test":
        exit(SelfTestRunner.runAll())
    case "--version", "-v", "version":
        print(BridgeProtocol.version)
        exit(0)
    case "--help", "-h", "help":
        printUsage()
        exit(0)
    default:
        // Allow direct flags like `--mode host` without explicit `run`.
        if command.hasPrefix("--") {
            guard let config = parseConfig(from: allArgs) else {
                exit(2)
            }
            let runner = DaemonRunner(config: config)
            activeDaemonRunner = runner
            runner.start()
            exit(0)
        }
        fputs("未知子命令: \(command)\n\n", stderr)
        printUsage()
        exit(2)
    }
}

entryMain()
