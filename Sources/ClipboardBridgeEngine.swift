import Cocoa
import Foundation

struct BridgeStatusSummary {
    var mode: BridgeMode
    var bidirectional: Bool
    var paused: Bool
    var pasteGuardActive: Bool
    var lastEvent: String
    var sentCount: Int
    var receivedCount: Int
}

final class ClipboardBridgeEngine {
    enum SendTrigger {
        case clientJumpActive
        case hostAutoBidirectional
        case manualPush
    }

    private struct SentRecord {
        let payloadId: String
        let snapshot: ClipboardSnapshot
        let imageHash: String
        let trigger: SendTrigger
        let startedAt: Date
        var restored: Bool
    }

    private struct CachedReceivedPayload {
        let image: DecodedBridgeImage
        let receivedAt: Date
        var ackCount: Int
    }

    private struct PendingReceiveCommit {
        let payloadId: String
        let image: DecodedBridgeImage
        let ackChangeCount: Int
        let token: AnyObject
    }

    var config: BridgeConfig
    var onStatusChange: ((BridgeStatusSummary) -> Void)?

    private let pasteboard: PasteboardProtocol
    private let workspace: WorkspaceStateProvider
    private let scheduler: BridgeScheduler
    private let logger: BridgeLogger
    private let now: () -> Date

    private(set) var isPaused: Bool = false
    private(set) var pasteGuardActive: Bool = false
    private(set) var sentCount: Int = 0
    private(set) var receivedCount: Int = 0
    private(set) var lastEvent: String = "就绪"

    private var lastObservedChangeCount: Int
    private var activeSendId: String?
    private var recentSentRecords: [String: SentRecord] = [:]
    private var pendingHostSendToken: AnyObject?
    private var pendingRestoreToken: AnyObject?
    private var pendingReceiveCommit: PendingReceiveCommit?

    // Loop prevention & duplicate suppression state
    private var lastBridgedImageHash: String?
    private var remoteOriginImageHash: String?
    private var recentlyReceived: [String: CachedReceivedPayload] = [:]
    private var cachedHashChangeCount: Int?
    private var cachedImageHash: String?

    // Cache bounds
    private let maxRecentPayloads = 12
    private let recentPayloadTTL: TimeInterval = 45.0
    private let recentSentTTL: TimeInterval = 90.0
    private let maxReAckCount = 2

    init(
        config: BridgeConfig,
        pasteboard: PasteboardProtocol = SystemPasteboardAdapter(),
        workspace: WorkspaceStateProvider = SystemWorkspaceStateProvider(),
        scheduler: BridgeScheduler = MainQueueBridgeScheduler(),
        logger: BridgeLogger? = nil,
        now: @escaping () -> Date = Date.init
    ) {
        self.config = config
        self.pasteboard = pasteboard
        self.workspace = workspace
        self.scheduler = scheduler
        self.logger = logger ?? BridgeLogger(verbose: config.verbose, filePath: config.logFilePath)
        self.now = now
        self.lastObservedChangeCount = pasteboard.changeCount
    }

    var statusSummary: BridgeStatusSummary {
        BridgeStatusSummary(
            mode: config.mode,
            bidirectional: config.bidirectional,
            paused: isPaused,
            pasteGuardActive: pasteGuardActive,
            lastEvent: lastEvent,
            sentCount: sentCount,
            receivedCount: receivedCount
        )
    }

    func setPasteGuardActive(_ active: Bool) {
        guard pasteGuardActive != active else { return }
        pasteGuardActive = active
        onStatusChange?(statusSummary)
    }

    func setPaused(_ paused: Bool) {
        guard isPaused != paused else { return }
        isPaused = paused
        if paused {
            cancelPendingHostSend()
            cancelPendingRestore()
            cancelPendingReceiveCommit()
            if let sendId = activeSendId, var record = recentSentRecords[sendId], !record.restored {
                restoreSnapshot(record.snapshot, reason: "暂停时恢复原始剪贴板")
                record.restored = true
                recentSentRecords[sendId] = record
                activeSendId = nil
            }
            updateStatus("已暂停")
        } else {
            lastObservedChangeCount = pasteboard.changeCount
            updateStatus("已恢复运行")
            processClipboard(reason: "resume")
        }
    }

    func setBidirectional(_ enabled: Bool) {
        config.bidirectional = enabled
        if !enabled {
            cancelPendingHostSend()
        }
        updateStatus(enabled ? "已开启双向自动回传" : "已关闭双向自动回传")
    }

    func isJumpViewerActive() -> Bool {
        guard let bundleId = workspace.frontmostBundleIdentifier else { return false }
        return bundleId == config.viewerBundlePrefix
            || bundleId.hasPrefix(config.viewerBundlePrefix + ".")
            || bundleId.hasPrefix(config.viewerBundlePrefix + "-")
    }

    func pollClipboard() {
        guard !isPaused else { return }
        let current = pasteboard.changeCount
        if current != lastObservedChangeCount {
            lastObservedChangeCount = current
            processClipboard(reason: "poll")
        }
    }

    func handleActiveAppChanged() {
        guard !isPaused else { return }
        processClipboard(reason: "app-switch")
    }

    /// Invoked synchronously right before Cmd+V reaches a local app (via CGEventTap).
    /// 1) Strips any active outgoing Base64 payload on this Mac so local apps paste pure image only.
    /// 2) Synchronously decodes a brand-new incoming remote payload that arrived before pollTimer ticked.
    @discardableResult
    func prepareForLocalPaste() -> Bool {
        guard !isPaused else { return false }

        // While Jump Desktop is frontmost on the local controlling Mac, Cmd+V targets the remote machine,
        // so do NOT strip the client's outgoing payload.
        if isJumpViewerActive() {
            return false
        }

        // Fast path 1: strip our active outgoing payload (e.g. hostAutoBidirectional / manualPush).
        if let sendId = activeSendId, var record = recentSentRecords[sendId], !record.restored {
            cancelPendingRestore()
            cancelPendingHostSend()
            if pasteboard.types.contains(.string),
               let text = pasteboard.string(forType: .string),
               case .payload(let currentId, _) = BridgeProtocol.parse(text),
               currentId == sendId {
                restoreSnapshot(
                    record.snapshot,
                    reason: "检测到本机 Cmd+V 粘贴，已提前剥离 Base64 并恢复纯图片 id=\(sendId.prefix(8))"
                )
                record.restored = true
                recentSentRecords[sendId] = record
                activeSendId = nil
                updateStatus("本机粘贴已自动剥离 Base64")
                return true
            }
            record.restored = true
            recentSentRecords[sendId] = record
            activeSendId = nil
        }

        // Fast path 2: if pasteboard changed within the last <150ms (before pollTimer ticked),
        // synchronously decode an incoming remote image or strip any echoed own payload.
        let currentCount = pasteboard.changeCount
        if currentCount != lastObservedChangeCount {
            if pasteboard.types.contains(.string), let text = pasteboard.string(forType: .string) {
                switch BridgeProtocol.parse(text) {
                case .payload(let payloadId, let base64):
                    if var sent = recentSentRecords[payloadId] {
                        cancelPendingRestore()
                        restoreSnapshot(sent.snapshot, reason: "本机 Cmd+V 拦截到自身回弹载荷，已恢复纯图片 id=\(payloadId.prefix(8))")
                        sent.restored = true
                        recentSentRecords[payloadId] = sent
                        if activeSendId == payloadId { activeSendId = nil }
                        return true
                    }
                    // Keep synchronous decode bounded (< ~2.2MB image -> < 25ms) so CGEventTap stays snappy.
                    if base64.count <= 3_000_000 {
                        lastObservedChangeCount = currentCount
                        handleIncomingPayload(payloadId: payloadId, base64: base64)
                        return true
                    }
                case .legacyPayload(let base64):
                    if base64.count <= 3_000_000 {
                        lastObservedChangeCount = currentCount
                        let syntheticId = "legacy-" + ImageCodec.sha256Hex(Data(base64.utf8)).prefix(12)
                        handleIncomingPayload(payloadId: String(syntheticId), base64: base64, allowAck: false)
                        return true
                    }
                case .acknowledgement(let ackId):
                    if recentSentRecords[ackId] != nil {
                        lastObservedChangeCount = currentCount
                        handleIncomingAck(ackId: ackId)
                        return true
                    }
                case .plainText:
                    break
                }
            }
        }

        return false
    }

    /// Manually push the current clipboard image to the remote machine (works in any mode).
    @discardableResult
    func pushCurrentClipboardImage(timeoutSeconds: TimeInterval? = nil) -> Bool {
        guard !isPaused else { return false }
        let types = pasteboard.types
        guard ImageCodec.isBridgeableImage(types: types, pasteboard: pasteboard) else {
            logger.warn("当前剪贴板没有可发送的图片")
            updateStatus("当前剪贴板无图片")
            return false
        }
        let timeout = timeoutSeconds ?? max(config.hostRestoreDelaySeconds, 6.0)
        return publishImagePayload(trigger: .manualPush, explicitRestoreDelay: timeout)
    }

    func processClipboard(reason: String) {
        guard !isPaused else { return }
        pruneCaches()

        let types = pasteboard.types
        guard !types.isEmpty else { return }

        let jumpActive = isJumpViewerActive()

        // 1. Inspect string payload / ACK first (only read .string when type is present).
        var parsedText: BridgeProtocol.ParsedText = .plainText
        if types.contains(.string), let currentText = pasteboard.string(forType: .string) {
            parsedText = BridgeProtocol.parse(currentText)
        }

        switch parsedText {
        case .acknowledgement(let ackId):
            handleIncomingAck(ackId: ackId)
            return

        case .payload(let payloadId, let base64):
            // If this is our own sent payload (active or recently sent):
            if var sent = recentSentRecords[payloadId] {
                if sent.trigger == .clientJumpActive && !jumpActive {
                    // User switched away from Jump Desktop back to a local Mac app: strip Base64 immediately.
                    cancelPendingRestore()
                    restoreSnapshot(sent.snapshot, reason: "切出 Jump Desktop，已恢复本地纯图片剪贴板 id=\(payloadId.prefix(8))")
                    sent.restored = true
                    recentSentRecords[payloadId] = sent
                    if activeSendId == payloadId {
                        activeSendId = nil
                    }
                    lastBridgedImageHash = nil
                } else if sent.restored {
                    // Remote/Fluid echoed our already-restored payload back: restore cleanly again.
                    restoreSnapshot(sent.snapshot, reason: "拦截到自身回弹载荷 id=\(payloadId.prefix(8))，已恢复本地纯图片剪贴板")
                }
                return
            }

            // Otherwise, this payload arrived from the remote machine -> decode immediately!
            handleIncomingPayload(payloadId: payloadId, base64: base64)
            return

        case .legacyPayload(let base64):
            let syntheticId = "legacy-" + ImageCodec.sha256Hex(Data(base64.utf8)).prefix(12)
            if recentSentRecords[String(syntheticId)] != nil {
                return
            }
            handleIncomingPayload(payloadId: String(syntheticId), base64: base64, allowAck: false)
            return

        case .plainText:
            if let commit = pendingReceiveCommit, pasteboard.changeCount != commit.ackChangeCount {
                logger.debug("检测到用户新剪贴板内容，取消待写入的解码图片 payload=\(commit.payloadId)")
                cancelPendingReceiveCommit()
            }
        }

        // 2. Non-image content on clipboard: clear active send & remote-origin suppression on poll.
        guard ImageCodec.isBridgeableImage(types: types, pasteboard: pasteboard) else {
            if reason == "poll" {
                cancelPendingHostSend()
                cancelPendingRestore()
                activeSendId = nil
                remoteOriginImageHash = nil
                lastBridgedImageHash = nil
            }
            return
        }

        // 3. Fast path: if we are neither inside Jump Desktop (for client send) nor configured for host auto-send,
        // avoid reading/hashing image data on unrelated local app switches.
        let needsClientSend = config.enablesClientSend && jumpActive
        let needsHostSend = config.enablesHostAutoSend && !jumpActive
        if !needsClientSend && !needsHostSend {
            if config.enablesClientSend && !jumpActive && remoteOriginImageHash == nil {
                lastBridgedImageHash = nil
            }
            return
        }

        // 4. Determine image fingerprint for deduplication & anti-loop protection.
        guard let currentImageHash = currentPasteboardImageHash(types: types) else {
            return
        }

        if let remoteHash = remoteOriginImageHash, remoteHash != currentImageHash {
            remoteOriginImageHash = nil
        }

        // Anti-loop: never re-send an image that originated from the remote machine.
        if remoteOriginImageHash == currentImageHash {
            logger.debug("跳过回传来自远端的图片 hash=\(currentImageHash.prefix(8))")
            return
        }

        // 5. Client send path (Local Mac -> Remote Mac / Windows) when Jump Desktop is frontmost.
        if needsClientSend {
            if lastBridgedImageHash != currentImageHash {
                _ = publishImagePayload(trigger: .clientJumpActive, explicitRestoreDelay: nil)
            }
            return
        }

        // 6. Host bidirectional auto-send path (Remote Mac -> Local Mac) when NOT inside Jump Desktop viewer.
        if needsHostSend {
            if lastBridgedImageHash != currentImageHash {
                scheduleHostBidirectionalSend(expectedChangeCount: pasteboard.changeCount, expectedHash: currentImageHash)
            }
        }
    }

    // MARK: - Outgoing (Encode & Publish)

    private func scheduleHostBidirectionalSend(expectedChangeCount: Int, expectedHash: String) {
        cancelPendingHostSend()
        let token = scheduler.schedule(after: config.hostSendDebounceSeconds) { [weak self] in
            guard let self, !self.isPaused else { return }
            self.pendingHostSendToken = nil
            guard self.pasteboard.changeCount == expectedChangeCount else { return }
            guard !self.isJumpViewerActive() else { return }
            guard self.remoteOriginImageHash != expectedHash else { return }
            guard self.lastBridgedImageHash != expectedHash else { return }
            _ = self.publishImagePayload(trigger: .hostAutoBidirectional, explicitRestoreDelay: nil)
        }
        pendingHostSendToken = token
    }

    @discardableResult
    private func publishImagePayload(trigger: SendTrigger, explicitRestoreDelay: TimeInterval?) -> Bool {
        cancelPendingRestore()

        let snapshot = pasteboard.snapshot()
        guard !snapshot.isEmpty else { return false }

        guard let encoded = ImageCodec.encodeFromPasteboard(pasteboard, maxBytes: config.maxImageBytes) else {
            let limitDesc = config.maxImageBytes >= 1024 * 1024
                ? String(format: "%.1f MB", Double(config.maxImageBytes) / (1024.0 * 1024.0))
                : "\(max(1, config.maxImageBytes / 1024)) KB"
            logger.warn("图片编码失败或超过最大体积限制 (\(limitDesc))，已跳过")
            updateStatus("图片过大或编码失败，已跳过")
            return false
        }

        let payloadId = UUID().uuidString
        let textPayload = BridgeProtocol.makePayload(id: payloadId, base64: encoded.transportData.base64EncodedString())
        let bridgedItems = snapshot.withStringPayload(textPayload, markTransient: config.markPayloadTransient)

        let newChangeCount = pasteboard.writeItems(bridgedItems)
        lastObservedChangeCount = newChangeCount
        lastBridgedImageHash = encoded.hash
        activeSendId = payloadId
        recentSentRecords[payloadId] = SentRecord(
            payloadId: payloadId,
            snapshot: snapshot,
            imageHash: encoded.hash,
            trigger: trigger,
            startedAt: now(),
            restored: false
        )
        sentCount += 1

        let kb = max(1, encoded.transportData.count / 1024)
        logger.info("已发布图片载荷 id=\(payloadId.prefix(8)) format=\(encoded.formatLabel) size=\(kb)KB trigger=\(trigger)")
        updateStatus("已发送图片 (\(kb) KB, \(encoded.formatLabel))")

        // Schedule an automatic restore after a generous delivery window (6-8s+) so even 5s sync hops succeed,
        // while switching away from Jump Desktop still strips Base64 immediately (0ms).
        let restoreDelay = explicitRestoreDelay ?? config.adaptiveRestoreDelay(for: trigger, payloadBytes: encoded.transportData.count)
        let token = scheduler.schedule(after: restoreDelay) { [weak self] in
            guard let self else { return }
            self.pendingRestoreToken = nil
            guard var record = self.recentSentRecords[payloadId], !record.restored else { return }
            // Only restore if the clipboard still holds our own payload (never overwrite newer user copy).
            if let text = self.pasteboard.string(forType: .string),
               case .payload(let currentId, _) = BridgeProtocol.parse(text),
               currentId == payloadId {
                self.restoreSnapshot(
                    record.snapshot,
                    reason: "发送窗口结束 (\(String(format: "%.1f", restoreDelay))s)，已自动恢复纯图片剪贴板 id=\(payloadId.prefix(8))"
                )
            }
            record.restored = true
            self.recentSentRecords[payloadId] = record
            if self.activeSendId == payloadId {
                self.activeSendId = nil
            }
        }
        pendingRestoreToken = token

        return true
    }

    private func handleIncomingAck(ackId: String) {
        // Look up in recentSentRecords (not just activeSendId) so late ACKs arriving after
        // switching away from Jump Desktop or repeated Windows ACKs are always absorbed cleanly.
        guard var record = recentSentRecords[ackId] else {
            logger.debug("忽略未匹配的 ACK id=\(ackId.prefix(8))")
            return
        }

        if activeSendId == ackId {
            cancelPendingRestore()
            activeSendId = nil
        }

        restoreSnapshot(record.snapshot, reason: "收到远端 ACK id=\(ackId.prefix(8))，已恢复纯图片剪贴板")
        record.restored = true
        recentSentRecords[ackId] = record
        updateStatus("同步完成 (已确认 ACK)")
    }

    // MARK: - Incoming (Decode & Write Immediately)

    private func handleIncomingPayload(payloadId: String, base64: String, allowAck: Bool = true) {
        cancelPendingHostSend()

        // If a legacy ACK commit is already scheduled for this exact payload, let it finish instead of resetting endlessly.
        if let existingCommit = pendingReceiveCommit, existingCommit.payloadId == payloadId {
            logger.debug("同一载荷 id=\(payloadId.prefix(8)) 正在等待写入，跳过重复重置")
            return
        }

        cancelPendingReceiveCommit()

        let decoded: DecodedBridgeImage
        let shouldSendAck: Bool

        if var cached = recentlyReceived[payloadId] {
            decoded = cached.image
            if config.sendAck && allowAck && cached.ackCount < maxReAckCount {
                cached.ackCount += 1
                recentlyReceived[payloadId] = cached
                shouldSendAck = true
                logger.debug("重复收到已解码载荷 id=\(payloadId.prefix(8))，补发 ACK (\(cached.ackCount)/\(maxReAckCount))")
            } else {
                shouldSendAck = false
                logger.debug("重复收到已解码载荷 id=\(payloadId.prefix(8))，直接恢复缓存图片")
            }
        } else {
            guard let freshlyDecoded = ImageCodec.decodeBase64Image(base64) else {
                logger.warn("解码 Base64 图片失败 id=\(payloadId.prefix(8))")
                updateStatus("图片解码失败")
                return
            }
            decoded = freshlyDecoded
            shouldSendAck = config.sendAck && allowAck
            recentlyReceived[payloadId] = CachedReceivedPayload(
                image: decoded,
                receivedAt: now(),
                ackCount: shouldSendAck ? 1 : maxReAckCount
            )
            receivedCount += 1
            let kb = max(1, decoded.pngData.count / 1024)
            logger.info("收到远端图片 id=\(payloadId.prefix(8)) \(decoded.pixelWidth)x\(decoded.pixelHeight) size=\(kb)KB")
            updateStatus("收到远端图片 (\(decoded.pixelWidth)x\(decoded.pixelHeight), \(kb) KB)")
        }

        // Clear any stale active send since remote clipboard took over.
        activeSendId = nil
        cancelPendingRestore()

        if shouldSendAck {
            // Optional legacy ACK mode (--send-ack): send ACK text briefly (marked transient), then write decoded image.
            let ackText = BridgeProtocol.makeAcknowledgement(id: payloadId)
            let ackItem = NSPasteboardItem()
            ackItem.setString(ackText, forType: .string)
            if config.markPayloadTransient {
                ackItem.setData(Data(), forType: BridgeProtocol.transientMarkerType)
                ackItem.setData(Data(), forType: BridgeProtocol.autoGeneratedMarkerType)
            }
            let ackChangeCount = pasteboard.writeItems([ackItem])
            lastObservedChangeCount = ackChangeCount

            let token = scheduler.schedule(after: config.ackHoldSeconds) { [weak self] in
                guard let self else { return }
                guard let commit = self.pendingReceiveCommit, commit.payloadId == payloadId else { return }
                self.pendingReceiveCommit = nil

                if self.pasteboard.changeCount != commit.ackChangeCount {
                    if let currentText = self.pasteboard.string(forType: .string) {
                        switch BridgeProtocol.parse(currentText) {
                        case .payload(let id, _) where id == payloadId:
                            break
                        case .acknowledgement(let id) where id == payloadId:
                            break
                        default:
                            self.logger.debug("ACK 等待期间检测到新剪贴板内容，放弃写入旧图片 id=\(payloadId.prefix(8))")
                            return
                        }
                    } else {
                        self.logger.debug("ACK 等待期间剪贴板已被非桥接内容替换，放弃写入 id=\(payloadId.prefix(8))")
                        return
                    }
                }

                self.commitDecodedImage(commit.image, payloadId: payloadId)
            }

            pendingReceiveCommit = PendingReceiveCommit(
                payloadId: payloadId,
                image: decoded,
                ackChangeCount: ackChangeCount,
                token: token
            )
        } else {
            // Default Mac<->Mac instant mode: write PNG + TIFF immediately with zero ACK text leakage!
            commitDecodedImage(decoded, payloadId: payloadId)
        }
    }

    private func commitDecodedImage(_ image: DecodedBridgeImage, payloadId: String) {
        let newCount = pasteboard.writeDecodedImage(image)
        lastObservedChangeCount = newCount
        remoteOriginImageHash = image.hash
        lastBridgedImageHash = image.hash
        logger.info("已写入本地剪贴板图片 (PNG+TIFF) id=\(payloadId.prefix(8)) hash=\(image.hash.prefix(8))")
        updateStatus("图片已就绪，可直接 Cmd+V (\(image.pixelWidth)x\(image.pixelHeight))")
    }

    // MARK: - Helpers

    private func restoreSnapshot(_ snapshot: ClipboardSnapshot, reason: String) {
        let items = snapshot.toPasteboardItems(markTransient: config.markRestoreTransient)
        guard !items.isEmpty else { return }
        let newCount = pasteboard.writeItems(items)
        lastObservedChangeCount = newCount
        logger.info(reason)
    }

    private func currentPasteboardImageHash(types: [NSPasteboard.PasteboardType]) -> String? {
        let currentCount = pasteboard.changeCount
        if cachedHashChangeCount == currentCount, let cachedImageHash {
            return cachedImageHash
        }

        var computed: String?
        if types.contains(.png), let png = pasteboard.data(forType: .png), ImageCodec.isPNG(png) {
            computed = ImageCodec.sha256Hex(png)
        } else if types.contains(.tiff), let tiff = pasteboard.data(forType: .tiff) {
            if let png = ImageCodec.convertToPNGPreservingDPI(tiff) {
                computed = ImageCodec.sha256Hex(png)
            } else {
                computed = ImageCodec.sha256Hex(tiff)
            }
        }

        cachedHashChangeCount = currentCount
        cachedImageHash = computed
        return computed
    }

    private func pruneCaches() {
        let currentNow = now()
        recentSentRecords = recentSentRecords.filter { currentNow.timeIntervalSince($0.value.startedAt) <= recentSentTTL }
        if recentSentRecords.count > maxRecentPayloads {
            let sorted = recentSentRecords.sorted { $0.value.startedAt > $1.value.startedAt }
            recentSentRecords = Dictionary(uniqueKeysWithValues: sorted.prefix(maxRecentPayloads).map { ($0.key, $0.value) })
        }

        recentlyReceived = recentlyReceived.filter { currentNow.timeIntervalSince($0.value.receivedAt) <= recentPayloadTTL }
        if recentlyReceived.count > maxRecentPayloads {
            let sorted = recentlyReceived.sorted { $0.value.receivedAt > $1.value.receivedAt }
            recentlyReceived = Dictionary(uniqueKeysWithValues: sorted.prefix(maxRecentPayloads).map { ($0.key, $0.value) })
        }
    }

    private func cancelPendingHostSend() {
        if let token = pendingHostSendToken {
            scheduler.cancel(token)
            pendingHostSendToken = nil
        }
    }

    private func cancelPendingRestore() {
        if let token = pendingRestoreToken {
            scheduler.cancel(token)
            pendingRestoreToken = nil
        }
    }

    private func cancelPendingReceiveCommit() {
        if let commit = pendingReceiveCommit {
            scheduler.cancel(commit.token)
            pendingReceiveCommit = nil
        }
    }

    private func updateStatus(_ message: String) {
        lastEvent = message
        onStatusChange?(statusSummary)
    }
}
