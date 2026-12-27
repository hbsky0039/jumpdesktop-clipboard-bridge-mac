import ApplicationServices
import Cocoa
import Foundation

final class LocalPasteGuard {
    private static let ansiVKeyCode: Int64 = 9

    var onBeforeLocalPaste: (() -> Void)?
    var onStateChange: ((Bool) -> Void)?

    private let logger: BridgeLogger
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var retryTimer: Timer?
    private(set) var isActive: Bool = false

    init(logger: BridgeLogger) {
        self.logger = logger
    }

    deinit {
        stop()
    }

    static func isAccessibilityTrusted(prompt: Bool = false) -> Bool {
        if prompt {
            let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
        return AXIsProcessTrusted()
    }

    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    static func isPasteShortcut(keyCode: Int64, flags: CGEventFlags, unicodeCharacter: String?) -> Bool {
        guard flags.contains(.maskCommand) else { return false }
        if flags.contains(.maskControl) {
            return false
        }
        if keyCode == ansiVKeyCode {
            return true
        }
        if let char = unicodeCharacter?.lowercased(), char == "v" {
            return true
        }
        return false
    }

    func start(warnIfUntrusted: Bool = true) {
        if tryInstallEventTap() {
            return
        }
        if warnIfUntrusted {
            logger.warn("未授予 macOS 辅助功能权限，本机 Cmd+V 防粘出 Base64 保护暂未启用；授权后将自动生效（无需重启）。")
        } else {
            logger.debug("未授予辅助功能权限，跳过启用 Cmd+V 粘贴保护（单向模式下可选）。")
        }
        scheduleRetryTimer()
    }

    func stop() {
        retryTimer?.invalidate()
        retryTimer = nil

        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            eventTap = nil
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        updateActive(false)
    }

    func requestPermissionAndOpenSettings() {
        let trusted = Self.isAccessibilityTrusted(prompt: true)
        if trusted {
            _ = tryInstallEventTap()
            return
        }
        Self.openAccessibilitySettings()
        scheduleRetryTimer()
    }

    @discardableResult
    private func tryInstallEventTap() -> Bool {
        guard eventTap == nil else {
            updateActive(true)
            return true
        }
        guard Self.isAccessibilityTrusted(prompt: false) else {
            updateActive(false)
            return false
        }

        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else {
                return Unmanaged.passUnretained(event)
            }
            let guardObj = Unmanaged<LocalPasteGuard>.fromOpaque(userInfo).takeUnretainedValue()
            return guardObj.handleTapEvent(type: type, event: event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: refcon
        ) else {
            updateActive(false)
            return false
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
            CFMachPortInvalidate(tap)
            updateActive(false)
            return false
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.eventTap = tap
        self.runLoopSource = source
        self.retryTimer?.invalidate()
        self.retryTimer = nil

        logger.info("已启用本机 Cmd+V 防粘出 Base64 保护 (CGEventTap)")
        updateActive(true)
        return true
    }

    private func handleTapEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
                logger.debug("CGEventTap 已自动重新启用")
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .keyDown else {
            return Unmanaged.passUnretained(event)
        }

        let flags = event.flags
        // Fast path: skip >99% of keystrokes without reading unicode or touching pasteboard.
        guard flags.contains(.maskCommand), !flags.contains(.maskControl) else {
            return Unmanaged.passUnretained(event)
        }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        var unicodeChar: String? = nil
        if keyCode != Self.ansiVKeyCode {
            var chars = [UniChar](repeating: 0, count: 4)
            var length: Int = 0
            event.keyboardGetUnicodeString(maxStringLength: chars.count, actualStringLength: &length, unicodeString: &chars)
            if length > 0 {
                unicodeChar = String(utf16CodeUnits: chars, count: length)
            }
        }

        if Self.isPasteShortcut(keyCode: keyCode, flags: flags, unicodeCharacter: unicodeChar) {
            onBeforeLocalPaste?()
        }

        return Unmanaged.passUnretained(event)
    }

    private func scheduleRetryTimer() {
        guard retryTimer == nil else { return }
        let timer = Timer(timeInterval: 2.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.tryInstallEventTap() {
                self.retryTimer?.invalidate()
                self.retryTimer = nil
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        retryTimer = timer
    }

    private func updateActive(_ active: Bool) {
        let changed = (isActive != active)
        isActive = active
        if changed {
            onStateChange?(active)
        }
    }
}
