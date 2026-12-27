import Cocoa
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Isolated Test Doubles (Never touch NSPasteboard.general)

private final class MockPasteboard: PasteboardProtocol {
    private(set) var changeCount: Int = 0
    private var storedItems: [PasteboardItemSnapshot] = []
    private var storedFileURLs: [URL]? = nil

    var types: [NSPasteboard.PasteboardType] {
        var result: [NSPasteboard.PasteboardType] = []
        for item in storedItems {
            for entry in item.entries where !result.contains(entry.type) {
                result.append(entry.type)
            }
        }
        return result
    }

    func string(forType type: NSPasteboard.PasteboardType) -> String? {
        guard let data = data(forType: type) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func data(forType type: NSPasteboard.PasteboardType) -> Data? {
        for item in storedItems {
            for entry in item.entries where entry.type == type {
                return entry.data
            }
        }
        return nil
    }

    func readFileURLs() -> [URL]? {
        storedFileURLs
    }

    func snapshot() -> ClipboardSnapshot {
        ClipboardSnapshot(items: storedItems)
    }

    @discardableResult
    func writeItems(_ items: [NSPasteboardItem]) -> Int {
        storedItems = items.map { item in
            let entries: [(type: NSPasteboard.PasteboardType, data: Data)] = item.types.compactMap { type in
                guard let d = item.data(forType: type) else { return nil }
                return (type: type, data: d)
            }
            return PasteboardItemSnapshot(entries: entries)
        }
        storedFileURLs = nil
        changeCount += 1
        return changeCount
    }

    @discardableResult
    func writeString(_ text: String) -> Int {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        return writeItems([item])
    }

    @discardableResult
    func writeDecodedImage(_ image: DecodedBridgeImage) -> Int {
        let item = NSPasteboardItem()
        item.setData(image.pngData, forType: .png)
        item.setData(image.tiffData, forType: .tiff)
        return writeItems([item])
    }

    func setRawSnapshot(_ entries: [(NSPasteboard.PasteboardType, Data)], fileURLs: [URL]? = nil) {
        storedItems = [PasteboardItemSnapshot(entries: entries)]
        storedFileURLs = fileURLs
        changeCount += 1
    }
}

private final class MockWorkspace: WorkspaceStateProvider {
    var frontmostBundleIdentifier: String?
    init(bundleId: String? = "com.apple.Safari") {
        self.frontmostBundleIdentifier = bundleId
    }
}

private final class FakeScheduler: BridgeScheduler {
    final class TaskToken {
        let fireAt: Date
        let block: () -> Void
        var cancelled = false
        init(fireAt: Date, block: @escaping () -> Void) {
            self.fireAt = fireAt
            self.block = block
        }
    }

    var currentDate: Date
    private var tasks: [TaskToken] = []

    init(start: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
        self.currentDate = start
    }

    func schedule(after delay: TimeInterval, block: @escaping () -> Void) -> AnyObject {
        let token = TaskToken(fireAt: currentDate.addingTimeInterval(delay), block: block)
        tasks.append(token)
        return token
    }

    func cancel(_ token: AnyObject) {
        (token as? TaskToken)?.cancelled = true
    }

    func advance(by seconds: TimeInterval) {
        let target = currentDate.addingTimeInterval(seconds)
        while true {
            let ready = tasks
                .filter { !$0.cancelled && $0.fireAt <= target }
                .sorted { $0.fireAt < $1.fireAt }
            guard let next = ready.first else { break }
            currentDate = next.fireAt
            next.cancelled = true
            next.block()
        }
        currentDate = target
        tasks.removeAll { $0.cancelled }
    }
}

/// Simulates Jump Desktop Fluid text-only bidirectional clipboard synchronization between two Macs.
private func simulateFluidTextSync(from source: MockPasteboard, to destination: MockPasteboard) {
    if source.types.contains(.string), let text = source.string(forType: .string) {
        if destination.string(forType: .string) != text || destination.types != [.string] {
            destination.writeString(text)
        }
    }
}

enum SelfTestRunner {
    struct TestFailure: Error, CustomStringConvertible {
        let description: String
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() {
            throw TestFailure(description: message)
        }
    }

    private static func makeTestPNG(width: Int, height: Int, dpi: Double = 144.0, color: (UInt8, UInt8, UInt8, UInt8)) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            pixels[i] = color.0
            pixels[i + 1] = color.1
            pixels[i + 2] = color.2
            pixels[i + 3] = color.3
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let cgImage = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else {
            throw TestFailure(description: "无法生成测试 CGImage")
        }

        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable, UTType.png.identifier as CFString, 1, nil) else {
            throw TestFailure(description: "无法创建 PNG 编码器")
        }
        let props: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi
        ]
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw TestFailure(description: "PNG 编码失败")
        }
        return mutable as Data
    }

    static func runAll() -> Int32 {
        let tests: [(String, () throws -> Void)] = [
            ("1. 本地 Mac -> 远程 Mac 零延迟即时落图（不写 ACK 文本）+ 自动恢复 + Retina DPI", testClientToHostInstantRoundTrip),
            ("2. 仅 PNG（无 TIFF）剪贴板项也能正常发送并恢复完整格式", testPngOnlyClipboardAndLosslessRestore),
            ("3. 切出 Jump Desktop 立即移除 Base64，且迟到 ACK 不会污染本地剪贴板", testLeaveJumpDesktopAndLateAckAbsorption),
            ("4. 远程 Mac -> 本地 Mac 自动双向回传（零 ACK）+ 防无限乒乓循环", testHostToClientBidirectionalAndAntiLoop),
            ("5. 双向回传发送窗口结束自动恢复远程纯图片剪贴板", testHostAutoSendTimeoutRestoresClipboard),
            ("6. 重复到达载荷与 Windows 重复 ACK 幂等处理", testDuplicatePayloadAndRepeatedAck),
            ("7. 兼容模式 (--send-ack) 下 ACK 等待期间保护用户新复制文本", testUserCopyDuringAckHoldIsProtected),
            ("8. 跳过 Finder 非图片文件复制与 Excel 富文本表格预览图", testSkipFinderNonImageAndExcelRichText),
            ("9. 兼容老版本无 payloadId 的 Base64 载荷格式", testLegacyPayloadCompatibility),
            ("10. 超大图片自动压缩降级与手动 push 模式", testOversizedImageCompressionAndManualPush),
            ("11. 真实系统命名 NSPasteboard (隔离于 general) 读写验证", testRealNamedSystemPasteboard),
            ("12. 双角色 both 模式互控切换（Mac A <-> Mac B）", testBothModeMutualControl),
            ("13. 被控端本机 Cmd+V 粘贴前同步剥离 Base64（绝不把 Base64 粘入本机应用）", testHostPrePasteStripsBase64),
            ("14. 控制端 Jump 前台 Cmd+V 不剥离，本机前台 Cmd+V 抢先同步解码入站图", testClientPrePasteGuardSemantics),
            ("15. LocalPasteGuard Cmd+V 快捷键识别（含 Shift/Option/Dvorak 与误触排除）", testPasteShortcutMatching)
        ]

        var passed = 0
        for (name, fn) in tests {
            do {
                try fn()
                print("PASS  \(name)")
                passed += 1
            } catch {
                fputs("FAIL  \(name): \(error)\n", stderr)
                return 1
            }
        }
        print("\n全部 \(passed)/\(tests.count) 项自测通过。")
        return 0
    }

    // MARK: - Test Cases

    private static func testClientToHostInstantRoundTrip() throws {
        let scheduler = FakeScheduler()
        let localPB = MockPasteboard()
        let remotePB = MockPasteboard()
        let localWS = MockWorkspace(bundleId: "com.apple.Safari")
        let remoteWS = MockWorkspace(bundleId: "com.apple.TextEdit")

        var clientCfg = BridgeConfig()
        clientCfg.mode = .client
        var hostCfg = BridgeConfig()
        hostCfg.mode = .host

        let client = ClipboardBridgeEngine(config: clientCfg, pasteboard: localPB, workspace: localWS, scheduler: scheduler, now: { scheduler.currentDate })
        let host = ClipboardBridgeEngine(config: hostCfg, pasteboard: remotePB, workspace: remoteWS, scheduler: scheduler, now: { scheduler.currentDate })

        let png = try makeTestPNG(width: 200, height: 120, dpi: 144.0, color: (30, 144, 255, 255))
        guard let tiff = ImageCodec.convertToTIFFPreservingDPI(png) else {
            throw TestFailure(description: "TIFF 生成失败")
        }

        // User copies Retina screenshot while Safari is frontmost -> must remain image-only!
        localPB.setRawSnapshot([(.png, png), (.tiff, tiff)])
        client.pollClipboard()
        try expect(localPB.string(forType: .string) == nil, "非 Jump Desktop 前台时不应写入 Base64 文本")

        // User switches to Jump Desktop -> client publishes Base64 alongside PNG+TIFF.
        localWS.frontmostBundleIdentifier = "com.p5sys.jump.mac.viewer"
        client.handleActiveAppChanged()
        let published = localPB.string(forType: .string) ?? ""
        try expect(published.hasPrefix(BridgeProtocol.payloadPrefix), "切入 Jump Desktop 后应发布 Base64 载荷")
        try expect(localPB.data(forType: .png) == png, "发布期间本地仍应保留 PNG 数据")
        try expect(!localPB.types.contains(BridgeProtocol.transientMarkerType), "外发 Base64 载荷默认不应带 TransientType，避免被同步通道忽略")

        // Simulate realistic 5-second sync latency before Fluid/clipboard delivers payload to Remote Mac!
        scheduler.advance(by: 5.0)
        try expect((localPB.string(forType: .string) ?? "").hasPrefix(BridgeProtocol.payloadPrefix), "5 秒同步延迟期间本地载荷不应被过早撤回")

        // Fluid syncs text to Remote Mac -> Host IMMEDIATELY writes PNG+TIFF with ZERO ACK text!
        simulateFluidTextSync(from: localPB, to: remotePB)
        host.pollClipboard()
        try expect(remotePB.string(forType: .string) == nil, "默认 Mac<->Mac 模式下远端不应写入任何 ACK 文本")
        try expect(!remotePB.types.contains(BridgeProtocol.transientMarkerType), "远端最终落盘的图片不应带 TransientType")
        try expect(remotePB.data(forType: .png) == png, "远端应立即拿到与源 PNG 完全一致的图片")
        guard let remoteTiff = remotePB.data(forType: .tiff) else {
            throw TestFailure(description: "远端应同时提供 TIFF 格式")
        }
        let dpi = ImageCodec.dpiMetadata(from: remoteTiff)
        try expect(dpi != nil && abs(dpi!.dpiX - 144.0) < 1.0, "远端 TIFF 应保留 144 DPI Retina 信息，实际: \(String(describing: dpi))")

        // After auto-restore window (8s), Local Mac silently restores original PNG+TIFF marked transient.
        scheduler.advance(by: 3.5)
        try expect(localPB.string(forType: .string) == nil, "发送窗口结束后本地应自动移除 Base64 文本")
        try expect(localPB.types.contains(BridgeProtocol.transientMarkerType), "本地恢复快照应带 TransientType 避免 Paste 重复记录")
        try expect(localPB.data(forType: .png) == png, "本地恢复后 PNG 应完整保留")
        try expect(localPB.data(forType: .tiff) == tiff, "本地恢复后 TIFF 应完整保留")
    }

    private static func testPngOnlyClipboardAndLosslessRestore() throws {
        let scheduler = FakeScheduler()
        let localPB = MockPasteboard()
        let localWS = MockWorkspace(bundleId: "com.p5sys.jump.mac.viewer.web")
        var cfg = BridgeConfig()
        cfg.mode = .client
        let client = ClipboardBridgeEngine(config: cfg, pasteboard: localPB, workspace: localWS, scheduler: scheduler, now: { scheduler.currentDate })

        let png = try makeTestPNG(width: 64, height: 64, dpi: 72.0, color: (10, 200, 90, 128))
        let customType = NSPasteboard.PasteboardType("com.example.custom-meta")
        let customBytes = Data("hello-meta".utf8)
        localPB.setRawSnapshot([(.png, png), (customType, customBytes)])
        client.pollClipboard()

        let text = localPB.string(forType: .string) ?? ""
        guard case .payload(let id, _) = BridgeProtocol.parse(text) else {
            throw TestFailure(description: "仅 PNG 剪贴板项未能编码发布")
        }

        // Receive ACK (e.g. from Windows) -> custom metadata & PNG must be restored intact immediately.
        localPB.writeString(BridgeProtocol.makeAcknowledgement(id: id))
        client.pollClipboard()
        try expect(localPB.data(forType: .png) == png, "恢复后应保留原 PNG")
        try expect(localPB.data(forType: customType) == customBytes, "恢复后应无损保留原始自定义剪贴板类型")
        try expect(localPB.string(forType: .string) == nil, "恢复后不应残留 Base64")
    }

    private static func testLeaveJumpDesktopAndLateAckAbsorption() throws {
        let scheduler = FakeScheduler()
        let localPB = MockPasteboard()
        let localWS = MockWorkspace(bundleId: "com.p5sys.jump.mac.viewer")
        var cfg = BridgeConfig()
        cfg.mode = .client
        let client = ClipboardBridgeEngine(config: cfg, pasteboard: localPB, workspace: localWS, scheduler: scheduler, now: { scheduler.currentDate })

        let png = try makeTestPNG(width: 48, height: 48, color: (255, 80, 0, 255))
        localPB.setRawSnapshot([(.png, png)])
        client.pollClipboard()
        let payloadText = localPB.string(forType: .string) ?? ""
        guard case .payload(let id, _) = BridgeProtocol.parse(payloadText) else {
            throw TestFailure(description: "Jump 前台应发布 Base64")
        }

        // Switch away from Jump Desktop -> strips Base64 immediately.
        localWS.frontmostBundleIdentifier = "com.tencent.xinWeChat"
        client.handleActiveAppChanged()
        try expect(localPB.string(forType: .string) == nil, "切到微信后必须立即移除 Base64 防止粘贴出乱码文本")
        try expect(localPB.data(forType: .png) == png, "切到微信后原图片必须保留")

        // Even if a late ACK arrives from Windows or a legacy host AFTER leaving Jump Desktop,
        // local Mac must absorb it and restore the original image instead of leaving ACK text on clipboard!
        scheduler.advance(by: 0.5)
        localPB.writeString(BridgeProtocol.makeAcknowledgement(id: id))
        client.pollClipboard()
        try expect(localPB.string(forType: .string) == nil, "切出 Jump 后到达的迟到 ACK 绝不能残留在本地剪贴板")
        try expect(localPB.data(forType: .png) == png, "吸收迟到 ACK 后本地原图片必须完整恢复")
    }

    private static func testHostToClientBidirectionalAndAntiLoop() throws {
        let scheduler = FakeScheduler()
        let localPB = MockPasteboard()
        let remotePB = MockPasteboard()
        let localWS = MockWorkspace(bundleId: "com.p5sys.jump.mac.viewer")
        let remoteWS = MockWorkspace(bundleId: "com.apple.Preview")

        var clientCfg = BridgeConfig()
        clientCfg.mode = .client
        var hostCfg = BridgeConfig()
        hostCfg.mode = .host
        hostCfg.bidirectional = true

        let client = ClipboardBridgeEngine(config: clientCfg, pasteboard: localPB, workspace: localWS, scheduler: scheduler, now: { scheduler.currentDate })
        let host = ClipboardBridgeEngine(config: hostCfg, pasteboard: remotePB, workspace: remoteWS, scheduler: scheduler, now: { scheduler.currentDate })

        // User takes screenshot on Remote Mac.
        let remotePng = try makeTestPNG(width: 100, height: 80, dpi: 144.0, color: (200, 40, 180, 255))
        remotePB.setRawSnapshot([(.png, remotePng)])
        host.pollClipboard()

        // After host debounce (0.18s), Remote Mac publishes Base64.
        scheduler.advance(by: 0.20)
        try expect((remotePB.string(forType: .string) ?? "").hasPrefix(BridgeProtocol.payloadPrefix), "开启双向模式后远端应发布 Base64")

        // Simulate 4.5s transport delay on reverse Remote->Local sync too!
        scheduler.advance(by: 4.5)
        try expect((remotePB.string(forType: .string) ?? "").hasPrefix(BridgeProtocol.payloadPrefix), "4.5 秒内远端载荷应保持可同步状态")

        // Fluid syncs Base64 to Local Mac -> Local Mac IMMEDIATELY writes decoded image (no ACK text!).
        simulateFluidTextSync(from: remotePB, to: localPB)
        client.pollClipboard()
        try expect(localPB.data(forType: .png) == remotePng, "本地 Mac 应立即拿到远端图片")
        try expect(localPB.string(forType: .string) == nil, "本地 Mac 剪贴板不应残留 ACK 或 Base64 文本")

        // After restore delay (6s), Remote Mac silently restores its original image-only clipboard.
        scheduler.advance(by: 2.0)
        try expect(remotePB.string(forType: .string) == nil, "远端发送窗口结束后应自动恢复纯图片")
        try expect(remotePB.data(forType: .png) == remotePng, "远端原图片应完好无损")

        // Anti-loop check: Jump Desktop is still frontmost, and switching away and back must NOT bounce remote image back!
        let sendsBefore = client.sentCount
        client.pollClipboard()
        localWS.frontmostBundleIdentifier = "com.apple.Notes"
        client.handleActiveAppChanged()
        localWS.frontmostBundleIdentifier = "com.p5sys.jump.mac.viewer"
        client.handleActiveAppChanged()
        scheduler.advance(by: 0.5)
        try expect(client.sentCount == sendsBefore, "来自远端的图片绝不能被本地 Mac 回弹成乒乓死循环")
        try expect(localPB.string(forType: .string) == nil, "切换应用回来后也不应重新包装远端图片")

        // And host must not re-send its restored image either!
        let hostSendsBefore = host.sentCount
        host.pollClipboard()
        scheduler.advance(by: 0.5)
        try expect(host.sentCount == hostSendsBefore, "远端恢复自己的图片后不应重复外发")
    }

    private static func testHostAutoSendTimeoutRestoresClipboard() throws {
        let scheduler = FakeScheduler()
        let remotePB = MockPasteboard()
        let remoteWS = MockWorkspace(bundleId: "com.apple.Finder")

        var hostCfg = BridgeConfig()
        hostCfg.mode = .host
        hostCfg.bidirectional = true
        hostCfg.hostSendDebounceSeconds = 0.1
        hostCfg.hostRestoreDelaySeconds = 1.0

        let host = ClipboardBridgeEngine(config: hostCfg, pasteboard: remotePB, workspace: remoteWS, scheduler: scheduler, now: { scheduler.currentDate })
        let png = try makeTestPNG(width: 40, height: 40, color: (12, 34, 56, 255))
        remotePB.setRawSnapshot([(.png, png)])
        host.pollClipboard()

        scheduler.advance(by: 0.15)
        try expect((remotePB.string(forType: .string) ?? "").hasPrefix(BridgeProtocol.payloadPrefix), "应先发布载荷")

        scheduler.advance(by: 1.05)
        try expect(remotePB.string(forType: .string) == nil, "发送窗口结束必须自动恢复纯图片剪贴板")
        try expect(remotePB.data(forType: .png) == png, "恢复后原图片应保留")
    }

    private static func testDuplicatePayloadAndRepeatedAck() throws {
        let scheduler = FakeScheduler()
        let localPB = MockPasteboard()
        let remotePB = MockPasteboard()
        let localWS = MockWorkspace(bundleId: "com.p5sys.jump.mac.viewer")
        let remoteWS = MockWorkspace(bundleId: "com.apple.Safari")

        var clientCfg = BridgeConfig()
        clientCfg.mode = .client
        var hostCfg = BridgeConfig()
        hostCfg.mode = .host

        let client = ClipboardBridgeEngine(config: clientCfg, pasteboard: localPB, workspace: localWS, scheduler: scheduler, now: { scheduler.currentDate })
        let host = ClipboardBridgeEngine(config: hostCfg, pasteboard: remotePB, workspace: remoteWS, scheduler: scheduler, now: { scheduler.currentDate })

        let png = try makeTestPNG(width: 50, height: 50, color: (77, 88, 99, 255))
        localPB.setRawSnapshot([(.png, png)])
        client.pollClipboard()
        let payloadText = localPB.string(forType: .string) ?? ""
        guard case .payload(let id, _) = BridgeProtocol.parse(payloadText) else {
            throw TestFailure(description: "未能生成 payload")
        }

        // Simulate Windows sending 3 repeated ACKs -> client restores image every time cleanly.
        for _ in 0..<3 {
            localPB.writeString(BridgeProtocol.makeAcknowledgement(id: id))
            client.pollClipboard()
            try expect(localPB.string(forType: .string) == nil, "重复 ACK 应持续恢复本地纯图片")
            try expect(localPB.data(forType: .png) == png, "重复 ACK 后图片仍保留")
        }

        // Simulate Fluid bouncing the same payload 5 times to host -> instant cache restore every time.
        for _ in 0..<5 {
            remotePB.writeString(payloadText)
            host.pollClipboard()
            try expect(remotePB.data(forType: .png) == png, "重复载荷到达时应立即恢复缓存图片")
            try expect(remotePB.string(forType: .string) == nil, "重复载荷后不应残留文本")
        }
        try expect(host.receivedCount == 1, "同一 payloadId 重复到达只应计为 1 次接收")
    }

    private static func testUserCopyDuringAckHoldIsProtected() throws {
        let scheduler = FakeScheduler()
        let remotePB = MockPasteboard()
        let remoteWS = MockWorkspace(bundleId: "com.apple.Terminal")
        var hostCfg = BridgeConfig()
        hostCfg.mode = .host
        hostCfg.sendAck = true
        let host = ClipboardBridgeEngine(config: hostCfg, pasteboard: remotePB, workspace: remoteWS, scheduler: scheduler, now: { scheduler.currentDate })

        let png = try makeTestPNG(width: 32, height: 32, color: (255, 0, 0, 255))
        let payload = BridgeProtocol.makePayload(id: "p-protect", base64: png.base64EncodedString())
        remotePB.writeString(payload)
        host.pollClipboard()
        try expect(remotePB.string(forType: .string) == BridgeProtocol.makeAcknowledgement(id: "p-protect"), "开启 --send-ack 时应处于 ACK 保持阶段")

        // User copies fresh text 100ms later!
        scheduler.advance(by: 0.1)
        remotePB.writeString("user-fresh-text")
        host.pollClipboard()

        // When original ACK hold fires, it must NOT overwrite user-fresh-text!
        scheduler.advance(by: 0.5)
        try expect(remotePB.string(forType: .string) == "user-fresh-text", "ACK 等待期间用户新复制的文本绝不能被覆盖")
    }

    private static func testSkipFinderNonImageAndExcelRichText() throws {
        let scheduler = FakeScheduler()
        let localPB = MockPasteboard()
        let localWS = MockWorkspace(bundleId: "com.p5sys.jump.mac.viewer")
        var cfg = BridgeConfig()
        cfg.mode = .client
        let client = ClipboardBridgeEngine(config: cfg, pasteboard: localPB, workspace: localWS, scheduler: scheduler, now: { scheduler.currentDate })

        let png = try makeTestPNG(width: 32, height: 32, color: (100, 100, 100, 255))
        guard let tiff = ImageCodec.convertToTIFFPreservingDPI(png) else {
            throw TestFailure(description: "TIFF 生成失败")
        }

        // Case A: Finder copied a PDF file with Finder icon TIFF.
        let pdfUrl = URL(fileURLWithPath: "/tmp/report.pdf")
        localPB.setRawSnapshot([
            (.fileURL, Data(pdfUrl.absoluteString.utf8)),
            (.tiff, tiff),
            (.string, Data("report.pdf".utf8))
        ], fileURLs: [pdfUrl])
        client.pollClipboard()
        try expect(localPB.string(forType: .string) == "report.pdf", "Finder 复制 PDF 不应被误桥接成图标图片")

        // Case B: Excel/Numbers copied cells with plain text + RTF + TIFF preview.
        localPB.setRawSnapshot([
            (.string, Data("ColA\tColB\n1\t2".utf8)),
            (.rtf, Data("{\\rtf1 ColA}".utf8)),
            (.tiff, tiff)
        ])
        client.pollClipboard()
        try expect(localPB.string(forType: .string) == "ColA\tColB\n1\t2", "Excel 表格复制不应被误替换为图片 Base64")
    }

    private static func testLegacyPayloadCompatibility() throws {
        let scheduler = FakeScheduler()
        let remotePB = MockPasteboard()
        let remoteWS = MockWorkspace(bundleId: "com.apple.Safari")
        var hostCfg = BridgeConfig()
        hostCfg.mode = .host
        let host = ClipboardBridgeEngine(config: hostCfg, pasteboard: remotePB, workspace: remoteWS, scheduler: scheduler, now: { scheduler.currentDate })

        let png = try makeTestPNG(width: 36, height: 36, color: (50, 200, 250, 255))
        let legacyText = BridgeProtocol.payloadPrefix + png.base64EncodedString()
        remotePB.writeString(legacyText)
        host.pollClipboard()

        try expect(remotePB.data(forType: .png) == png, "老格式无 payloadId 载荷应能直接解码为 PNG")
        try expect(remotePB.data(forType: .tiff) != nil, "老格式解码后也应提供 TIFF")
    }

    private static func testOversizedImageCompressionAndManualPush() throws {
        let scheduler = FakeScheduler()
        let remotePB = MockPasteboard()
        let remoteWS = MockWorkspace(bundleId: "com.apple.Preview")

        var hostCfg = BridgeConfig()
        hostCfg.mode = .host
        hostCfg.bidirectional = false
        hostCfg.maxImageBytes = 24 * 1024

        let host = ClipboardBridgeEngine(config: hostCfg, pasteboard: remotePB, workspace: remoteWS, scheduler: scheduler, now: { scheduler.currentDate })

        let width = 512
        let height = 512
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 4
                let r = Int((sin(Double(x) * 0.03) * 0.5 + 0.5) * 200.0 + Double(y) * 0.1)
                let g = Int((cos(Double(y) * 0.025) * 0.5 + 0.5) * 180.0 + Double(x) * 0.12)
                let b = Int((sin(Double(x + y) * 0.02) * 0.5 + 0.5) * 220.0)
                pixels[idx] = UInt8(clamping: r)
                pixels[idx + 1] = UInt8(clamping: g)
                pixels[idx + 2] = UInt8(clamping: b)
                pixels[idx + 3] = 255
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let cgImage = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else {
            throw TestFailure(description: "无法创建测试大图")
        }
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable, UTType.png.identifier as CFString, 1, nil) else {
            throw TestFailure(description: "无法创建 PNG 编码器")
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        CGImageDestinationFinalize(dest)
        let bigPng = mutable as Data
        try expect(bigPng.count > hostCfg.maxImageBytes, "测试图 PNG 应超过限制 (\(bigPng.count) bytes)")

        remotePB.setRawSnapshot([(.png, bigPng)])
        host.pollClipboard()
        try expect(remotePB.string(forType: .string) == nil, "默认 host 单向模式不应自动外发")

        let ok = host.pushCurrentClipboardImage(timeoutSeconds: 0.8)
        try expect(ok, "手动 push 应通过降级压缩成功发布")
        let payloadText = remotePB.string(forType: .string) ?? ""
        guard case .payload(_, let b64) = BridgeProtocol.parse(payloadText),
              let raw = Data(base64Encoded: b64) else {
            throw TestFailure(description: "手动 push 未写入有效载荷")
        }
        try expect(raw.count <= hostCfg.maxImageBytes, "压缩后的传输字节应 <= 限制，实际 \(raw.count)")
        try expect(ImageCodec.decodeBase64Image(b64) != nil, "压缩后的图片必须可正常解码")

        scheduler.advance(by: 0.9)
        try expect(remotePB.data(forType: .png) == bigPng, "手动 push 结束后应无损恢复原大图")
    }

    private static func testRealNamedSystemPasteboard() throws {
        let pbName = NSPasteboard.Name("com.jump.clipboard-bridge-mac.selftest.\(UUID().uuidString)")
        let rawPB = NSPasteboard(name: pbName)
        defer { rawPB.releaseGlobally() }

        let adapter = SystemPasteboardAdapter(pasteboard: rawPB)
        let png = try makeTestPNG(width: 64, height: 48, dpi: 144.0, color: (40, 120, 220, 255))
        guard let decoded = ImageCodec.decodeImageBytes(png) else {
            throw TestFailure(description: "真实图片解码失败")
        }

        adapter.writeDecodedImage(decoded)
        try expect(adapter.types.contains(.png), "真实命名剪贴板应包含 PNG")
        try expect(adapter.types.contains(.tiff), "真实命名剪贴板应包含 TIFF")
        try expect(adapter.data(forType: .png) == png, "真实命名剪贴板读取的 PNG 应一致")

        let snap = adapter.snapshot()
        try expect(!snap.isEmpty, "真实命名剪贴板 snapshot 不应为空")
        let bridged = snap.withStringPayload("CLIPBOARD_IMAGE_BASE64:test-id:AAAA")
        adapter.writeItems(bridged)
        try expect(adapter.string(forType: .string) == "CLIPBOARD_IMAGE_BASE64:test-id:AAAA", "应能写入并读回字符串载荷")
        try expect(adapter.data(forType: .png) == png, "叠加字符串载荷时原 PNG 仍应保留")

        adapter.writeItems(snap.toPasteboardItems())
        try expect(adapter.string(forType: .string) == nil, "恢复 snapshot 后不应残留字符串载荷")
        try expect(adapter.data(forType: .png) == png, "恢复 snapshot 后 PNG 应无损保留")
    }

    private static func testBothModeMutualControl() throws {
        let scheduler = FakeScheduler()
        let pbA = MockPasteboard()
        let pbB = MockPasteboard()
        let wsA = MockWorkspace(bundleId: "com.apple.Safari")
        let wsB = MockWorkspace(bundleId: "com.apple.Finder")

        var cfg = BridgeConfig()
        cfg.mode = .both
        cfg.bidirectional = false

        let macA = ClipboardBridgeEngine(config: cfg, pasteboard: pbA, workspace: wsA, scheduler: scheduler, now: { scheduler.currentDate })
        let macB = ClipboardBridgeEngine(config: cfg, pasteboard: pbB, workspace: wsB, scheduler: scheduler, now: { scheduler.currentDate })

        // Direction 1: Mac A controls Mac B
        let img1 = try makeTestPNG(width: 80, height: 60, color: (20, 100, 240, 255))
        pbA.setRawSnapshot([(.png, img1)])
        macA.pollClipboard()
        try expect(pbA.string(forType: .string) == nil, "both 模式非 Jump 前台时不应干扰本地剪贴板")

        wsA.frontmostBundleIdentifier = "com.p5sys.jump.mac.viewer"
        macA.handleActiveAppChanged()
        simulateFluidTextSync(from: pbA, to: pbB)
        macB.pollClipboard()
        try expect(pbB.data(forType: .png) == img1, "Mac A -> Mac B 应立即成功同步")
        scheduler.advance(by: 8.5)
        try expect(pbA.string(forType: .string) == nil, "Mac A 应已自动恢复纯图片")

        // Direction 2: Later Mac B controls Mac A
        wsA.frontmostBundleIdentifier = "com.apple.Notes"
        macA.handleActiveAppChanged()
        let img2 = try makeTestPNG(width: 90, height: 70, color: (240, 120, 30, 255))
        pbB.setRawSnapshot([(.png, img2)])
        macB.pollClipboard()
        wsB.frontmostBundleIdentifier = "com.p5sys.jump.mac.viewer"
        macB.handleActiveAppChanged()
        simulateFluidTextSync(from: pbB, to: pbA)
        macA.pollClipboard()
        try expect(pbA.data(forType: .png) == img2, "Mac B -> Mac A 应立即成功同步")
        scheduler.advance(by: 8.5)
        try expect(pbB.string(forType: .string) == nil, "Mac B 应已自动恢复纯图片")
    }

    private static func testHostPrePasteStripsBase64() throws {
        let scheduler = FakeScheduler()
        let hostPB = MockPasteboard()
        let hostWS = MockWorkspace(bundleId: "com.google.antigravity")

        var hostCfg = BridgeConfig()
        hostCfg.mode = .host
        hostCfg.bidirectional = true

        let host = ClipboardBridgeEngine(config: hostCfg, pasteboard: hostPB, workspace: hostWS, scheduler: scheduler, now: { scheduler.currentDate })

        let png = try makeTestPNG(width: 160, height: 90, dpi: 144.0, color: (18, 120, 210, 255))
        guard let tiff = ImageCodec.convertToTIFFPreservingDPI(png) else {
            throw TestFailure(description: "TIFF 生成失败")
        }

        // User copies image on controlled Mac (host --bidirectional).
        hostPB.setRawSnapshot([(.png, png), (.tiff, tiff)])
        host.pollClipboard()

        // After 0.18s debounce, host publishes Base64 alongside PNG+TIFF.
        scheduler.advance(by: 0.25)
        try expect((hostPB.string(forType: .string) ?? "").hasPrefix(BridgeProtocol.payloadPrefix), "双向模式下 0.18s 后应发布 Base64")

        // User presses Cmd+V inside Antigravity on the controlled Mac at t=0.5s!
        scheduler.advance(by: 0.25)
        let stripped = host.prepareForLocalPaste()
        try expect(stripped, "本机 Cmd+V 保护应立即命中并剥离 Base64")
        try expect(hostPB.string(forType: .string) == nil, "剥离后绝不能残留 Base64 文本")
        try expect(hostPB.data(forType: .png) == png, "剥离后原 PNG 必须完整保留")
        try expect(hostPB.data(forType: .tiff) == tiff, "剥离后原 TIFF 必须完整保留")

        // Subsequent polls / repeated Cmd+V must NOT re-publish Base64 for the same image!
        let sendsAfterFirstPaste = host.sentCount
        host.pollClipboard()
        scheduler.advance(by: 1.0)
        try expect(host.sentCount == sendsAfterFirstPaste, "剥离恢复后不应再次对同一张图重复叠加 Base64")
        try expect(hostPB.string(forType: .string) == nil, "再次粘贴前仍应保持纯图片剪贴板")
    }

    private static func testClientPrePasteGuardSemantics() throws {
        let scheduler = FakeScheduler()
        let clientPB = MockPasteboard()
        let clientWS = MockWorkspace(bundleId: "com.p5sys.jump.mac.viewer")

        var clientCfg = BridgeConfig()
        clientCfg.mode = .client

        let client = ClipboardBridgeEngine(config: clientCfg, pasteboard: clientPB, workspace: clientWS, scheduler: scheduler, now: { scheduler.currentDate })
        let png = try makeTestPNG(width: 96, height: 64, color: (60, 180, 75, 255))

        // Case A: While Jump Desktop IS frontmost, Cmd+V goes to the remote machine -> MUST NOT strip client's outgoing payload!
        clientPB.setRawSnapshot([(.png, png)])
        client.pollClipboard()
        try expect((clientPB.string(forType: .string) ?? "").hasPrefix(BridgeProtocol.payloadPrefix), "Jump 前台应发布 Base64")
        let strippedInJump = client.prepareForLocalPaste()
        try expect(!strippedInJump, "Jump Desktop 前台按 Cmd+V 不应剥离发往远端的载荷")
        try expect((clientPB.string(forType: .string) ?? "").hasPrefix(BridgeProtocol.payloadPrefix), "Jump 前台载荷应完好保留")

        // Case B: User switches to local Antigravity and a remote image arrives <150ms ago (before pollTimer ticks).
        clientWS.frontmostBundleIdentifier = "com.google.antigravity"
        client.handleActiveAppChanged()
        let remoteImg = try makeTestPNG(width: 72, height: 72, color: (230, 50, 90, 255))
        clientPB.writeString(BridgeProtocol.makePayload(id: "fast-remote-1", base64: remoteImg.base64EncodedString()))

        // Without waiting for pollClipboard(), Cmd+V arrives immediately -> prepareForLocalPaste() decodes synchronously!
        let decodedSynchronously = client.prepareForLocalPaste()
        try expect(decodedSynchronously, "本机按 Cmd+V 时应抢先同步解码刚到达的远端图片")
        try expect(clientPB.string(forType: .string) == nil, "同步解码后不应残留 Base64 文本")
        try expect(clientPB.data(forType: .png) == remoteImg, "同步解码后应立刻写入纯 PNG 图片")
    }

    private static func testPasteShortcutMatching() throws {
        try expect(LocalPasteGuard.isPasteShortcut(keyCode: 9, flags: .maskCommand, unicodeCharacter: nil), "标准 Cmd+V 应命中")
        try expect(LocalPasteGuard.isPasteShortcut(keyCode: 9, flags: [.maskCommand, .maskShift], unicodeCharacter: nil), "Cmd+Shift+V 应命中")
        try expect(LocalPasteGuard.isPasteShortcut(keyCode: 9, flags: [.maskCommand, .maskAlternate, .maskShift], unicodeCharacter: nil), "Cmd+Opt+Shift+V 应命中")
        try expect(LocalPasteGuard.isPasteShortcut(keyCode: 47, flags: .maskCommand, unicodeCharacter: "v"), "非 QWERTY 布局字符 v 应命中")
        try expect(!LocalPasteGuard.isPasteShortcut(keyCode: 9, flags: [], unicodeCharacter: "v"), "普通按键 v 不应命中")
        try expect(!LocalPasteGuard.isPasteShortcut(keyCode: 9, flags: [.maskCommand, .maskControl], unicodeCharacter: "v"), "Ctrl+Cmd+V 不应误判为粘贴")
        try expect(!LocalPasteGuard.isPasteShortcut(keyCode: 8, flags: .maskCommand, unicodeCharacter: "c"), "Cmd+C 不应命中")
    }
}
