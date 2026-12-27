import Cocoa
import Foundation

final class MenuBarController: NSObject {
    var onRequestPasteGuardPermission: (() -> Void)?

    private let engine: ClipboardBridgeEngine
    private let logFilePath: String?
    private let statusItem: NSStatusItem

    private let modeItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let stateItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let statsItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let pasteGuardItem = NSMenuItem(title: "", action: #selector(requestPasteGuard), keyEquivalent: "")
    private let pushItem = NSMenuItem(title: "立即发送当前剪贴板图片", action: #selector(pushNow), keyEquivalent: "")
    private let bidirectionalItem = NSMenuItem(title: "自动双向回传 (远程 -> 本地)", action: #selector(toggleBidirectional), keyEquivalent: "")
    private let pauseItem = NSMenuItem(title: "暂停同步", action: #selector(togglePause), keyEquivalent: "")
    private let openLogItem = NSMenuItem(title: "打开日志文件", action: #selector(openLog), keyEquivalent: "")
    private let quitItem = NSMenuItem(title: "退出", action: #selector(quitApp), keyEquivalent: "q")

    init(engine: ClipboardBridgeEngine, logFilePath: String?, onRequestPasteGuardPermission: (() -> Void)? = nil) {
        self.engine = engine
        self.logFilePath = logFilePath
        self.onRequestPasteGuardPermission = onRequestPasteGuardPermission
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        configureMenu()
        refreshUI(engine.statusSummary)
        engine.onStatusChange = { [weak self] summary in
            DispatchQueue.main.async {
                self?.refreshUI(summary)
            }
        }
    }

    private func configureMenu() {
        if let button = statusItem.button {
            if let image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: "Jump Clipboard Bridge") {
                image.isTemplate = true
                button.image = image
            } else {
                button.title = "JCB"
            }
            button.toolTip = "Jump Desktop Clipboard Bridge (Mac)"
        }

        let menu = NSMenu()
        modeItem.isEnabled = false
        stateItem.isEnabled = false
        statsItem.isEnabled = false

        pasteGuardItem.target = self
        pushItem.target = self
        bidirectionalItem.target = self
        pauseItem.target = self
        openLogItem.target = self
        quitItem.target = self

        menu.addItem(modeItem)
        menu.addItem(stateItem)
        menu.addItem(statsItem)
        if engine.config.mode == .host || engine.config.mode == .both {
            menu.addItem(pasteGuardItem)
        }
        menu.addItem(.separator())
        menu.addItem(pushItem)
        if engine.config.mode == .host || engine.config.mode == .both {
            menu.addItem(bidirectionalItem)
        }
        menu.addItem(pauseItem)
        if logFilePath != nil {
            menu.addItem(.separator())
            menu.addItem(openLogItem)
        }
        menu.addItem(.separator())
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func refreshUI(_ summary: BridgeStatusSummary) {
        modeItem.title = "模式: \(summary.mode.displayName)"
        stateItem.title = "状态: \(summary.lastEvent)"
        statsItem.title = "已发送: \(summary.sentCount)  |  已接收: \(summary.receivedCount)"
        bidirectionalItem.state = summary.bidirectional ? .on : .off
        pauseItem.title = summary.paused ? "恢复同步" : "暂停同步"

        if summary.pasteGuardActive {
            pasteGuardItem.title = "✓ 本机 Cmd+V 防粘出 Base64 已开启"
            pasteGuardItem.isEnabled = false
        } else if summary.bidirectional {
            pasteGuardItem.title = "⚠️ 开启本机 Cmd+V 防 Base64 保护（点此授权）"
            pasteGuardItem.isEnabled = true
        } else {
            pasteGuardItem.title = "本机 Cmd+V 粘贴保护: 未授权（单向模式无需开启）"
            pasteGuardItem.isEnabled = true
        }

        if let button = statusItem.button {
            let symbolName: String
            if summary.paused {
                symbolName = "pause.circle"
            } else if summary.bidirectional && !summary.pasteGuardActive && (summary.mode == .host || summary.mode == .both) {
                symbolName = "exclamationmark.triangle"
            } else {
                symbolName = "doc.on.clipboard"
            }
            if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "Jump Clipboard Bridge") {
                image.isTemplate = true
                button.image = image
            }
        }
    }

    @objc private func requestPasteGuard() {
        onRequestPasteGuardPermission?()
    }

    @objc private func pushNow() {
        _ = engine.pushCurrentClipboardImage()
    }

    @objc private func toggleBidirectional() {
        engine.setBidirectional(!engine.config.bidirectional)
    }

    @objc private func togglePause() {
        engine.setPaused(!engine.isPaused)
    }

    @objc private func openLog() {
        guard let logFilePath else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: logFilePath))
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
