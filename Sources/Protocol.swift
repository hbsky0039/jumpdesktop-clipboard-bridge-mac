import Cocoa
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum BridgeProtocol {
    static let payloadPrefix = "CLIPBOARD_IMAGE_BASE64:"
    static let acknowledgementPrefix = "CLIPBOARD_IMAGE_ACK:"
    static let defaultViewerBundlePrefix = "com.p5sys.jump.mac.viewer"
    static let version = "1.0.0"

    static func makePayload(id: String, base64: String) -> String {
        "\(payloadPrefix)\(id):\(base64)"
    }

    static func makeAcknowledgement(id: String) -> String {
        "\(acknowledgementPrefix)\(id)"
    }

    enum ParsedText: Equatable {
        case acknowledgement(id: String)
        case payload(id: String, base64: String)
        case legacyPayload(base64: String)
        case plainText
    }

    static func parse(_ text: String) -> ParsedText {
        if text.hasPrefix(acknowledgementPrefix) {
            let id = String(text.dropFirst(acknowledgementPrefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !id.isEmpty {
                return .acknowledgement(id: id)
            }
            return .plainText
        }

        if text.hasPrefix(payloadPrefix) {
            let body = text.dropFirst(payloadPrefix.count)
            if let colonIndex = body.firstIndex(of: ":") {
                let id = String(body[..<colonIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
                let base64 = String(body[body.index(after: colonIndex)...])
                if !id.isEmpty && !base64.isEmpty {
                    return .payload(id: id, base64: base64)
                }
            } else {
                let base64 = String(body).trimmingCharacters(in: .whitespacesAndNewlines)
                if !base64.isEmpty {
                    return .legacyPayload(base64: base64)
                }
            }
        }

        return .plainText
    }
}

enum BridgeMode: String {
    case client
    case host
    case both

    var displayName: String {
        switch self {
        case .client: return "控制端 (Client)"
        case .host: return "被控端 (Host)"
        case .both: return "双角色 (Both)"
        }
    }
}

struct BridgeConfig {
    var mode: BridgeMode = .both
    var bidirectional: Bool = false
    var menubar: Bool = false
    var verbose: Bool = false
    var viewerBundlePrefix: String = BridgeProtocol.defaultViewerBundlePrefix
    var pollIntervalSeconds: TimeInterval = 0.15
    var ackHoldSeconds: TimeInterval = 0.40
    var hostSendDebounceSeconds: TimeInterval = 0.18
    var hostAckTimeoutSeconds: TimeInterval = 1.60
    var maxImageBytes: Int = 8 * 1024 * 1024
    var logFilePath: String? = nil

    var enablesClientSend: Bool {
        mode == .client || mode == .both
    }

    var enablesHostAutoSend: Bool {
        bidirectional && (mode == .host || mode == .both)
    }
}

struct PasteboardItemSnapshot: Equatable {
    let entries: [(type: NSPasteboard.PasteboardType, data: Data)]

    static func == (lhs: PasteboardItemSnapshot, rhs: PasteboardItemSnapshot) -> Bool {
        guard lhs.entries.count == rhs.entries.count else { return false }
        for (a, b) in zip(lhs.entries, rhs.entries) {
            if a.type != b.type || a.data != b.data {
                return false
            }
        }
        return true
    }

    func toPasteboardItem() -> NSPasteboardItem {
        let item = NSPasteboardItem()
        for entry in entries {
            item.setData(entry.data, forType: entry.type)
        }
        return item
    }
}

struct ClipboardSnapshot: Equatable {
    let items: [PasteboardItemSnapshot]

    var isEmpty: Bool {
        items.isEmpty
    }

    func withStringPayload(_ payload: String) -> [NSPasteboardItem] {
        guard !items.isEmpty else {
            let item = NSPasteboardItem()
            item.setString(payload, forType: .string)
            return [item]
        }

        return items.enumerated().map { index, snapshot in
            let item = NSPasteboardItem()
            for entry in snapshot.entries {
                if index == 0 && (entry.type == .string || entry.type == .rtf || entry.type == .html) {
                    continue
                }
                item.setData(entry.data, forType: entry.type)
            }
            if index == 0 {
                item.setString(payload, forType: .string)
            }
            return item
        }
    }

    func toPasteboardItems() -> [NSPasteboardItem] {
        items.map { $0.toPasteboardItem() }
    }
}

struct EncodedBridgeImage: Equatable {
    let transportData: Data
    let canonicalPngData: Data
    let hash: String
    let formatLabel: String
}

struct DecodedBridgeImage: Equatable {
    let pngData: Data
    let tiffData: Data
    let hash: String
    let pixelWidth: Int
    let pixelHeight: Int
}

enum ImageCodec {
    private static let pngMagic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    private static let imageFileExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "bmp", "tif", "tiff", "webp", "heic", "heif"
    ]
    private static let finderIconType = NSPasteboard.PasteboardType("com.apple.icns")

    static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func isPNG(_ data: Data) -> Bool {
        guard data.count >= pngMagic.count else { return false }
        return Array(data.prefix(pngMagic.count)) == pngMagic
    }

    /// Decide whether a pasteboard currently holds a bridgeable bitmap image rather than
    /// a Finder non-image file copy or a rich-text spreadsheet selection (e.g. Excel/Numbers).
    static func isBridgeableImage(types: [NSPasteboard.PasteboardType], pasteboard: PasteboardProtocol) -> Bool {
        let hasPng = types.contains(.png)
        let hasTiff = types.contains(.tiff)
        guard hasPng || hasTiff else { return false }

        // Skip Finder copies of non-image files (folders, PDFs, ZIPs) that carry an icon TIFF.
        if types.contains(.fileURL) {
            if let urls = pasteboard.readFileURLs(), !urls.isEmpty {
                if urls.count > 1 {
                    return false
                }
                let ext = urls[0].pathExtension.lowercased()
                if !imageFileExtensions.contains(ext) {
                    return false
                }
                // Finder copying an image file without PNG bitmap data often puts only a small Finder icon.
                if !hasPng && types.contains(finderIconType) {
                    return false
                }
            }
        }

        // Skip rich text / spreadsheet table selections (e.g., Excel/Numbers/Word) that attach a preview TIFF
        // alongside plain text + RTF. Web "Copy Image" normally lacks RTF or has empty plain text.
        if !hasPng && types.contains(.rtf) && types.contains(.string) {
            if let plain = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !plain.isEmpty,
               BridgeProtocol.parse(plain) == .plainText {
                return false
            }
        }

        return true
    }

    /// Extract a stable canonical PNG representation + size-bounded transport bytes from a pasteboard.
    static func encodeFromPasteboard(_ pasteboard: PasteboardProtocol, maxBytes: Int) -> EncodedBridgeImage? {
        let canonicalPng: Data
        if let existingPng = pasteboard.data(forType: .png), isPNG(existingPng) {
            canonicalPng = existingPng
        } else if let tiffData = pasteboard.data(forType: .tiff),
                  let convertedPng = convertToPNGPreservingDPI(tiffData) {
            canonicalPng = convertedPng
        } else {
            return nil
        }

        let hash = sha256Hex(canonicalPng)
        if canonicalPng.count <= maxBytes {
            return EncodedBridgeImage(
                transportData: canonicalPng,
                canonicalPngData: canonicalPng,
                hash: hash,
                formatLabel: "PNG"
            )
        }

        // Oversized image: try opaque JPEG first (dramatically smaller for photos / desktop screenshots).
        if let jpegData = convertToJPEGPreservingDPI(canonicalPng, quality: 0.85, requireOpaque: true),
           jpegData.count <= maxBytes {
            return EncodedBridgeImage(
                transportData: jpegData,
                canonicalPngData: canonicalPng,
                hash: hash,
                formatLabel: "JPEG-85"
            )
        }

        // Next try progressive downscaling so ultra-large 5K/6K screenshots still transfer cleanly.
        for scale in [0.75, 0.5, 0.35] {
            if let scaledPng = downscaleImageToPNG(canonicalPng, scale: scale),
               scaledPng.count <= maxBytes {
                return EncodedBridgeImage(
                    transportData: scaledPng,
                    canonicalPngData: canonicalPng,
                    hash: hash,
                    formatLabel: "PNG-\(Int(scale * 100))%"
                )
            }
            if let scaledJpeg = downscaleImageToJPEG(canonicalPng, scale: scale, quality: 0.82),
               scaledJpeg.count <= maxBytes {
                return EncodedBridgeImage(
                    transportData: scaledJpeg,
                    canonicalPngData: canonicalPng,
                    hash: hash,
                    formatLabel: "JPEG-\(Int(scale * 100))%"
                )
            }
        }

        return nil
    }

    /// Decode a Base64 image string into dual macOS clipboard representations (PNG + TIFF),
    /// preserving Retina DPI metadata.
    static func decodeBase64Image(_ base64: String) -> DecodedBridgeImage? {
        guard let rawBytes = Data(base64Encoded: base64, options: .ignoreUnknownCharacters),
              !rawBytes.isEmpty else {
            return nil
        }
        return decodeImageBytes(rawBytes)
    }

    static func decodeImageBytes(_ rawBytes: Data) -> DecodedBridgeImage? {
        guard let source = CGImageSourceCreateWithData(rawBytes as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }

        let pngData: Data
        if isPNG(rawBytes) {
            pngData = rawBytes
        } else if let converted = convertToPNGPreservingDPI(rawBytes) {
            pngData = converted
        } else {
            return nil
        }

        let tiffData: Data
        if let convertedTiff = convertToTIFFPreservingDPI(pngData) {
            tiffData = convertedTiff
        } else if let nsImage = NSImage(data: pngData), let fallbackTiff = nsImage.tiffRepresentation {
            tiffData = fallbackTiff
        } else {
            return nil
        }

        return DecodedBridgeImage(
            pngData: pngData,
            tiffData: tiffData,
            hash: sha256Hex(pngData),
            pixelWidth: cgImage.width,
            pixelHeight: cgImage.height
        )
    }

    static func dpiMetadata(from data: Data) -> (dpiX: Double, dpiY: Double)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return nil
        }
        if let x = props[kCGImagePropertyDPIWidth] as? Double,
           let y = props[kCGImagePropertyDPIHeight] as? Double,
           x > 0, y > 0 {
            return (x, y)
        }
        if let tiffProps = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
           let x = tiffProps[kCGImagePropertyTIFFXResolution] as? Double,
           let y = tiffProps[kCGImagePropertyTIFFYResolution] as? Double,
           x > 0, y > 0 {
            return (x, y)
        }
        return nil
    }

    static func convertToPNGPreservingDPI(_ inputData: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(inputData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        let dpi = dpiMetadata(from: inputData)
        return encodeCGImage(cgImage, utType: UTType.png.identifier as CFString, dpi: dpi, extraProperties: [:])
    }

    static func convertToTIFFPreservingDPI(_ inputData: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(inputData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        let dpi = dpiMetadata(from: inputData)
        return encodeCGImage(cgImage, utType: UTType.tiff.identifier as CFString, dpi: dpi, extraProperties: [:])
    }

    private static func convertToJPEGPreservingDPI(_ inputData: Data, quality: Double, requireOpaque: Bool) -> Data? {
        guard let source = CGImageSourceCreateWithData(inputData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        if requireOpaque && hasAlpha(cgImage) {
            return nil
        }
        let dpi = dpiMetadata(from: inputData)
        return encodeCGImage(
            cgImage,
            utType: UTType.jpeg.identifier as CFString,
            dpi: dpi,
            extraProperties: [kCGImageDestinationLossyCompressionQuality: quality]
        )
    }

    private static func downscaleImageToPNG(_ inputData: Data, scale: Double) -> Data? {
        guard let scaled = scaledCGImage(from: inputData, scale: scale, opaqueBackground: false) else { return nil }
        let dpi = dpiMetadata(from: inputData).map { ($0.dpiX * scale, $0.dpiY * scale) }
        return encodeCGImage(scaled, utType: UTType.png.identifier as CFString, dpi: dpi, extraProperties: [:])
    }

    private static func downscaleImageToJPEG(_ inputData: Data, scale: Double, quality: Double) -> Data? {
        guard let scaled = scaledCGImage(from: inputData, scale: scale, opaqueBackground: true) else { return nil }
        let dpi = dpiMetadata(from: inputData).map { ($0.dpiX * scale, $0.dpiY * scale) }
        return encodeCGImage(
            scaled,
            utType: UTType.jpeg.identifier as CFString,
            dpi: dpi,
            extraProperties: [kCGImageDestinationLossyCompressionQuality: quality]
        )
    }

    private static func scaledCGImage(from inputData: Data, scale: Double, opaqueBackground: Bool) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(inputData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        let newWidth = max(1, Int(Double(cgImage.width) * scale))
        let newHeight = max(1, Int(Double(cgImage.height) * scale))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let alphaInfo: CGImageAlphaInfo = opaqueBackground ? .noneSkipLast : .premultipliedLast
        guard let ctx = CGContext(
            data: nil,
            width: newWidth,
            height: newHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: alphaInfo.rawValue
        ) else {
            return nil
        }
        if opaqueBackground {
            ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: newWidth, height: newHeight))
        }
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: newWidth, height: newHeight))
        return ctx.makeImage()
    }

    private static func hasAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        default:
            return true
        }
    }

    private static func encodeCGImage(
        _ cgImage: CGImage,
        utType: CFString,
        dpi: (dpiX: Double, dpiY: Double)?,
        extraProperties: [CFString: Any]
    ) -> Data? {
        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(mutableData, utType, 1, nil) else {
            return nil
        }
        var properties = extraProperties
        if let dpi {
            properties[kCGImagePropertyDPIWidth] = dpi.dpiX
            properties[kCGImagePropertyDPIHeight] = dpi.dpiY
            if utType == (UTType.tiff.identifier as CFString) {
                properties[kCGImagePropertyTIFFDictionary] = [
                    kCGImagePropertyTIFFXResolution: dpi.dpiX,
                    kCGImagePropertyTIFFYResolution: dpi.dpiY,
                    kCGImagePropertyTIFFResolutionUnit: 2 // inches
                ] as [CFString: Any]
            }
        }
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return mutableData as Data
    }
}
