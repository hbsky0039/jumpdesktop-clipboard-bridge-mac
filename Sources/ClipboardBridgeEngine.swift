import Cocoa
import Foundation

struct BridgeStatusSummary {
    var mode: BridgeMode
    var bidirectional: Bool
    var paused: Bool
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

    private struct PendingSend {
        let payloadId: String
        let snapshot: ClipboardSnapshot
        let imageHash: String
        let trigger: SendTrigger
        let startedAt: Date
        var acknowledged: Bool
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
    private(set) var sentCount: Int = 0
    private(set) var receivedCount: Int = 0
    private(set) var lastEvent: String = "就绪"

    private var lastObservedChangeCount: Int
    private var pendingSend: PendingSend?
    private var pendingHostSendToken: AnyObject?
    private var pendingHostTimeoutToken: AnyObject?
    private var pendingReceiveCommit: PendingReceiveCommit?

    // Loop prevention & duplicate suppression state
    private var lastBridgedImageHash: String?
    private var remoteOriginImageHash: String?
    private var recentlyReceived: [String: CachedReceivedPayload] = [:]
    private var cachedHashChangeCount: Int?
    private var cachedImageHash: String?

    // Cache bounds
    private let maxRecentPayloads = 8
    private let recentPayloadTTL: TimeInterval = 20.0
    private let acknowledgedSendTTL: TimeInterval = 15.0
    private let maxReAckCount = 3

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
            lastEvent: lastEvent,
            sentCount: sentCount,
            receivedCount: receivedCount
        )
    }

    func setPaused(_ paused: Bool) {
        guard isPaused != paused else { return }
        isPaused = paused
        if paused {
            cancelPendingHostSend()
            cancelPendingReceiveCommit()
            if let send = pendingSend, !send.acknowledged {
                restoreSnapshot(send.snapshot, reason: "暂停时恢复原始剪贴板")
                pendingSend = nil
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
        return bundleId == config.viewerBundlePrefix || bundleId.hasPrefix(config.viewerBundlePrefix + ".") || bundleId.hasPrefix(config.viewerBundlePrefix + "-")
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
        let timeout = timeoutSeconds ?? max(config.hostAckTimeoutSeconds, 2.2)
        return publishImagePayload(trigger: .manualPush, restoreTimeout: timeout)
    }

    func processClipboard(reason: String) {
        guard !isPaused else { return }
        pruneRecentPayloads()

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
            // If this is our own active outgoing payload:
            if let activeSend = pendingSend, activeSend.payloadId == payloadId {
                if activeSend.trigger == .clientJumpActive && !jumpActive {
                    // User switched away from Jump Desktop back to a local Mac app: strip Base64 immediately.
                    restoreSnapshot(activeSend.snapshot, reason: "切出 Jump Desktop，恢复本地纯图片剪贴板")
                    pendingSend = nil
                    lastBridgedImageHash = nil
                    cancelPendingHostTimeout()
                }
                return
            }

            // Otherwise, this payload arrived from the remote machine -> decode & ACK!
            handleIncomingPayload(payloadId: payloadId, base64: base64)
            return

        case .legacyPayload(let base64):
            // Legacy payload without payloadId (compatible with older Mac clients).
            let syntheticId = "legacy-" + ImageCodec.sha256Hex(Data(base64.utf8)).prefix(12)
            if let activeSend = pendingSend, activeSend.payloadId == String(syntheticId) {
                return
            }
            handleIncomingPayload(payloadId: String(syntheticId), base64: base64, sendAck: false)
            return

        case .plainText:
            // If a receive commit was pending and clipboard changed to user's own unrelated text/data,
            // cancel the pending commit so we don't clobber what the user just copied.
            if let commit = pendingReceiveCommit, pasteboard.changeCount != commit.ackChangeCount {
                logger.debug("检测到用户新剪贴板内容，取消待写入的解码图片 payload=\(commit.payloadId)")
                cancelPendingReceiveCommit()
            }
        }

        // 2. If clipboard no longer holds an image, clear pending send/origin state when user copied new non-image content.
        guard ImageCodec.isBridgeableImage(types: types, pasteboard: pasteboard) else {
            if pendingSend != nil && reason == "poll" {
                cancelPendingHostSend()
                cancelPendingHostTimeout()
                pendingSend = nil
            }
            if reason == "poll" {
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

        // If the user copied a DIFFERENT image locally, clear old remote-origin suppression.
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
                _ = publishImagePayload(trigger: .clientJumpActive, restoreTimeout: nil)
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
            _ = self.publishImagePayload(
                trigger: .hostAutoBidirectional,
                restoreTimeout: self.config.hostAckTimeoutSeconds
            )
        }
        pendingHostSendToken = token
    }

    @discardableResult
    private func publishImagePayload(trigger: SendTrigger, restoreTimeout: TimeInterval?) -> Bool {
        cancelPendingHostTimeout()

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
        let bridgedItems = snapshot.withStringPayload(textPayload)

        let newChangeCount = pasteboard.writeItems(bridgedItems)
        lastObservedChangeCount = newChangeCount
        lastBridgedImageHash = encoded.hash
        pendingSend = PendingSend(
            payloadId: payloadId,
            snapshot: snapshot,
            imageHash: encoded.hash,
            trigger: trigger,
            startedAt: now(),
            acknowledged: false
        )
        sentCount += 1

        let kb = max(1, encoded.transportData.count / 1024)
        logger.info("已发布图片载荷 id=\(payloadId.prefix(8)) format=\(encoded.formatLabel) size=\(kb)KB trigger=\(trigger)")
        updateStatus("已发送图片 (\(kb) KB, \(encoded.formatLabel))")

        if let timeout = restoreTimeout {
            let token = scheduler.schedule(after: timeout) { [weak self] in
                guard let self else { return }
                self.pendingHostTimeoutToken = nil
                guard let activeSend = self.pendingSend, activeSend.payloadId == payloadId, !activeSend.acknowledged else {
                    return
                }
                // Only restore if the clipboard still holds our own payload (don't overwrite newer user copy).
                if let text = self.pasteboard.string(forType: .string),
                   case .payload(let currentId, _) = BridgeProtocol.parse(text),
                   currentId == payloadId {
                    self.restoreSnapshot(activeSend.snapshot, reason: "等待 ACK 超时 (\(String(format: "%.1f", timeout))s)，已恢复纯图片剪贴板")
                }
                self.pendingSend = nil
            }
            pendingHostTimeoutToken = token
        }

        return true
    }

    private func handleIncomingAck(ackId: String) {
        guard var send = pendingSend, send.payloadId == ackId else {
            logger.debug("忽略未匹配的 ACK id=\(ackId.prefix(8))")
            return
        }

        cancelPendingHostTimeout()
        restoreSnapshot(send.snapshot, reason: "收到远端 ACK id=\(ackId.prefix(8))，已恢复纯图片剪贴板")
        send.acknowledged = true
        // Retain pendingSend briefly so repeated ACKs from Windows/Fluid are also absorbed cleanly.
        pendingSend = send
        updateStatus("同步完成 (已确认 ACK)")
    }

    // MARK: - Incoming (Decode & ACK)

    private func handleIncomingPayload(payloadId: String, base64: String, sendAck: Bool = true) {
        cancelPendingReceiveCommit()
        cancelPendingHostSend()

        let decoded: DecodedBridgeImage
        let shouldSendAck: Bool

        if var cached = recentlyReceived[payloadId] {
            decoded = cached.image
            if sendAck && cached.ackCount < maxReAckCount {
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
            recentlyReceived[payloadId] = CachedReceivedPayload(
                image: decoded,
                receivedAt: now(),
                ackCount: sendAck ? 1 : maxReAckCount
            )
            shouldSendAck = sendAck
            receivedCount += 1
            let kb = max(1, decoded.pngData.count / 1024)
            logger.info("收到远端图片 id=\(payloadId.prefix(8)) \(decoded.pixelWidth)x\(decoded.pixelHeight) size=\(kb)KB")
            updateStatus("收到远端图片 (\(decoded.pixelWidth)x\(decoded.pixelHeight), \(kb) KB)")
        }

        // Clear any stale outgoing state since remote clipboard took over.
        pendingSend = nil
        cancelPendingHostTimeout()

        if shouldSendAck {
            let ackText = BridgeProtocol.makeAcknowledgement(id: payloadId)
            let ackChangeCount = pasteboard.writeString(ackText)
            lastObservedChangeCount = ackChangeCount

            let token = scheduler.schedule(after: config.ackHoldSeconds) { [weak self] in
                guard let self else { return }
                guard let commit = self.pendingReceiveCommit, commit.payloadId == payloadId else { return }
                self.pendingReceiveCommit = nil

                // Protect against clobbering a brand-new clipboard item copied by the user during ACK hold.
                if self.pasteboard.changeCount != commit.ackChangeCount {
                    if let currentText = self.pasteboard.string(forType: .string) {
                        switch BridgeProtocol.parse(currentText) {
                        case .payload(let id, _) where id == payloadId:
                            break // Jump Desktop bounced the same payload back; safe to write decoded image.
                        case .acknowledgement(let id) where id == payloadId:
                            break // Same ACK; safe to write decoded image.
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
        let items = snapshot.toPasteboardItems()
        guard !items.isEmpty else { return }
        let newCount = pasteboard.writeItems(items)
        lastObservedChangeCount = newCount
        logger.debug(reason)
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
            // Hash converted PNG when TIFF-only so it matches canonical decoded PNG hashes cleanly.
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

    private func pruneRecentPayloads() {
        let currentNow = now()
        if let send = pendingSend, send.acknowledged, currentNow.timeIntervalSince(send.startedAt) > acknowledgedSendTTL {
            pendingSend = nil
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

    private func cancelPendingHostTimeout() {
        if let token = pendingHostTimeoutToken {
            scheduler.cancel(token)
            pendingHostTimeoutToken = nil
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
