import Cocoa
import Foundation

protocol PasteboardProtocol: AnyObject {
    var changeCount: Int { get }
    var types: [NSPasteboard.PasteboardType] { get }
    func string(forType type: NSPasteboard.PasteboardType) -> String?
    func data(forType type: NSPasteboard.PasteboardType) -> Data?
    func readFileURLs() -> [URL]?
    func snapshot() -> ClipboardSnapshot
    @discardableResult
    func writeItems(_ items: [NSPasteboardItem]) -> Int
    @discardableResult
    func writeString(_ text: String) -> Int
    @discardableResult
    func writeDecodedImage(_ image: DecodedBridgeImage) -> Int
}

final class SystemPasteboardAdapter: PasteboardProtocol {
    private let pasteboard: NSPasteboard

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    var changeCount: Int {
        pasteboard.changeCount
    }

    var types: [NSPasteboard.PasteboardType] {
        pasteboard.types ?? []
    }

    func string(forType type: NSPasteboard.PasteboardType) -> String? {
        pasteboard.string(forType: type)
    }

    func data(forType type: NSPasteboard.PasteboardType) -> Data? {
        pasteboard.data(forType: type)
    }

    func readFileURLs() -> [URL]? {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        return pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL]
    }

    func snapshot() -> ClipboardSnapshot {
        guard let pbItems = pasteboard.pasteboardItems, !pbItems.isEmpty else {
            return ClipboardSnapshot(items: [])
        }

        // Preserve concrete data representations while skipping dynamic promise-only types
        // that cannot be materialized synchronously.
        var snapshots: [PasteboardItemSnapshot] = []
        for pbItem in pbItems {
            var entries: [(type: NSPasteboard.PasteboardType, data: Data)] = []
            for type in pbItem.types {
                if let data = pbItem.data(forType: type) {
                    entries.append((type: type, data: data))
                }
            }
            if !entries.isEmpty {
                snapshots.append(PasteboardItemSnapshot(entries: entries))
            }
        }
        return ClipboardSnapshot(items: snapshots)
    }

    @discardableResult
    func writeItems(_ items: [NSPasteboardItem]) -> Int {
        pasteboard.clearContents()
        pasteboard.writeObjects(items)
        return pasteboard.changeCount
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
}

protocol WorkspaceStateProvider: AnyObject {
    var frontmostBundleIdentifier: String? { get }
}

final class SystemWorkspaceStateProvider: WorkspaceStateProvider {
    var frontmostBundleIdentifier: String? {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    }
}

protocol BridgeScheduler: AnyObject {
    func schedule(after delay: TimeInterval, block: @escaping () -> Void) -> AnyObject
    func cancel(_ token: AnyObject)
}

final class MainQueueBridgeScheduler: BridgeScheduler {
    func schedule(after delay: TimeInterval, block: @escaping () -> Void) -> AnyObject {
        let workItem = DispatchWorkItem(block: block)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
        return workItem
    }

    func cancel(_ token: AnyObject) {
        (token as? DispatchWorkItem)?.cancel()
    }
}

final class BridgeLogger {
    private let verbose: Bool
    private let filePath: String?
    private let dateFormatter: ISO8601DateFormatter

    init(verbose: Bool, filePath: String? = nil) {
        self.verbose = verbose
        self.filePath = filePath
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.dateFormatter = formatter
    }

    func info(_ message: String) {
        emit(level: "INFO", message: message)
    }

    func debug(_ message: String) {
        guard verbose else { return }
        emit(level: "DEBUG", message: message)
    }

    func warn(_ message: String) {
        emit(level: "WARN", message: message)
    }

    private let maxLogBytes: UInt64 = 5 * 1024 * 1024

    private func emit(level: String, message: String) {
        let line = "[\(dateFormatter.string(from: Date()))] [\(level)] \(message)\n"
        guard let data = line.data(using: .utf8) else { return }

        if let filePath {
            appendToFile(data, path: filePath)
            if isatty(STDOUT_FILENO) != 0 {
                FileHandle.standardOutput.write(data)
            }
        } else {
            FileHandle.standardOutput.write(data)
        }
    }

    private func appendToFile(_ data: Data, path: String) {
        let url = URL(fileURLWithPath: path)
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
           let size = attrs[.size] as? UInt64,
           size > maxLogBytes {
            let backupPath = path + ".1"
            try? FileManager.default.removeItem(atPath: backupPath)
            try? FileManager.default.moveItem(atPath: path, toPath: backupPath)
        }
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        }
    }
}
