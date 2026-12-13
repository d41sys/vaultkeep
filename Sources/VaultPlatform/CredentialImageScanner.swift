import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Errors thrown while loading or scanning an image for QR codes and credential text.
public enum ImageScanError: Error, LocalizedError, Equatable, Sendable {
    case fileTooLarge
    case unreadableImage
    case noImageOnPasteboard
    case nothingFound

    public var errorDescription: String? {
        switch self {
        case .fileTooLarge:
            "That image is larger than 25 MB."
        case .unreadableImage:
            "Could not read that image."
        case .noImageOnPasteboard:
            "There is no image on the clipboard."
        case .nothingFound:
            "No QR code or login text was found in that image."
        }
    }
}

/// Raw on-device Vision extraction results from a scanned image.
public struct ImageScanResult: Equatable, Sendable {
    public let qrPayloads: [String]
    public let ocrLines: [String]

    public init(qrPayloads: [String], ocrLines: [String]) {
        self.qrPayloads = qrPayloads
        self.ocrLines = ocrLines
    }
}

/// 100% on-device Vision + ImageIO scanner for QR codes and credential screenshots.
/// Never writes images to disk or retains image bytes beyond the active scan call.
public enum CredentialImageScanner {
    /// Maximum allowed input image byte size (25 MiB), enforced before decoding.
    public static let maxImageBytes = 25 * 1024 * 1024
    private static let maxPixelDimension = 4096

    /// Scans an in-memory `CGImage` off the main actor using on-device Vision QR detection and OCR.
    public static func scan(cgImage: CGImage) async throws -> ImageScanResult {
        try await Task.detached(priority: .userInitiated) {
            try performVisionScan(on: cgImage)
        }.value
    }

    /// Validates file type and size (<= 25 MiB) before opening, downsamples safely with EXIF transform,
    /// and scans off the main actor.
    public static func scan(fileURL: URL) async throws -> ImageScanResult {
        try await Task.detached(priority: .userInitiated) {
            let resolvedURL = fileURL.resolvingSymlinksInPath()
            let attributes: [FileAttributeKey: Any]
            do {
                attributes = try FileManager.default.attributesOfItem(atPath: resolvedURL.path(percentEncoded: false))
            } catch {
                throw ImageScanError.unreadableImage
            }

            guard let fileType = attributes[.type] as? FileAttributeType, fileType == .typeRegular else {
                throw ImageScanError.unreadableImage
            }
            guard let fileSize = (attributes[.size] as? NSNumber)?.int64Value, fileSize >= 0 else {
                throw ImageScanError.unreadableImage
            }
            guard fileSize <= Int64(maxImageBytes) else {
                throw ImageScanError.fileTooLarge
            }

            if let resourceValues = try? fileURL.resourceValues(forKeys: [.fileSizeKey]),
               let reportedSize = resourceValues.fileSize,
               reportedSize > maxImageBytes {
                throw ImageScanError.fileTooLarge
            }

            let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, sourceOptions as CFDictionary),
                  let image = decodeDownsampledImage(from: source) else {
                throw ImageScanError.unreadableImage
            }
            return try performVisionScan(on: image)
        }.value
    }

    /// Reads an image from the system clipboard (enforcing the 25 MiB cap before decoding) and scans it on device.
    public static func scanFromPasteboard() async throws -> ImageScanResult {
        let payload = try await MainActor.run { try readPasteboardImage() }
        switch payload {
        case .data(let data):
            return try await scanImageData(data)
        case .fileURL(let url):
            return try await scan(fileURL: url)
        }
    }

    // MARK: - Private helpers

    private enum PasteboardPayload: Sendable {
        case data(Data)
        case fileURL(URL)
    }

    private static func scanImageData(_ data: Data) async throws -> ImageScanResult {
        guard data.count <= maxImageBytes else {
            throw ImageScanError.fileTooLarge
        }
        return try await Task.detached(priority: .userInitiated) {
            let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary),
                  let image = decodeDownsampledImage(from: source) else {
                throw ImageScanError.unreadableImage
            }
            return try performVisionScan(on: image)
        }.value
    }

    private static func decodeDownsampledImage(from source: CGImageSource) -> CGImage? {
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelDimension,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary)
    }

    private static func performVisionScan(on cgImage: CGImage) throws -> ImageScanResult {
        let barcodeRequest = VNDetectBarcodesRequest()
        barcodeRequest.symbologies = [.qr]

        let textRequest = VNRecognizeTextRequest()
        textRequest.recognitionLevel = .accurate
        textRequest.usesLanguageCorrection = false

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try handler.perform([barcodeRequest, textRequest])

        let qrPayloads = (barcodeRequest.results ?? [])
            .compactMap { $0.payloadStringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let ocrLines = (textRequest.results ?? [])
            .compactMap { $0.topCandidates(1).first?.string.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard !qrPayloads.isEmpty || !ocrLines.isEmpty else {
            throw ImageScanError.nothingFound
        }
        return ImageScanResult(qrPayloads: qrPayloads, ocrLines: ocrLines)
    }

    @MainActor
    private static func readPasteboardImage() throws -> PasteboardPayload {
        #if os(macOS)
        let pasteboard = NSPasteboard.general
        let preferredTypes: [NSPasteboard.PasteboardType] = [
            .png,
            NSPasteboard.PasteboardType(UTType.jpeg.identifier),
            NSPasteboard.PasteboardType(UTType.heic.identifier),
            .tiff,
        ]
        for type in preferredTypes {
            if let data = pasteboard.data(forType: type), !data.isEmpty {
                guard data.count <= maxImageBytes else { throw ImageScanError.fileTooLarge }
                return .data(data)
            }
        }
        if let items = pasteboard.pasteboardItems {
            for item in items {
                for type in item.types {
                    if let utType = UTType(type.rawValue), utType.conforms(to: .image),
                       let data = item.data(forType: type), !data.isEmpty {
                        guard data.count <= maxImageBytes else { throw ImageScanError.fileTooLarge }
                        return .data(data)
                    }
                }
            }
        }
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] {
            for url in urls {
                if let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType,
                   type.conforms(to: .image) {
                    return .fileURL(url)
                }
            }
        }
        throw ImageScanError.noImageOnPasteboard
        #elseif canImport(UIKit)
        let pasteboard = UIPasteboard.general
        let preferredTypes = [
            UTType.png.identifier,
            UTType.jpeg.identifier,
            UTType.heic.identifier,
            UTType.image.identifier,
        ]
        for type in preferredTypes {
            if let data = pasteboard.data(forPasteboardType: type), !data.isEmpty {
                guard data.count <= maxImageBytes else { throw ImageScanError.fileTooLarge }
                return .data(data)
            }
        }
        if pasteboard.hasImages, let image = pasteboard.image, let data = image.pngData(), !data.isEmpty {
            guard data.count <= maxImageBytes else { throw ImageScanError.fileTooLarge }
            return .data(data)
        }
        throw ImageScanError.noImageOnPasteboard
        #else
        throw ImageScanError.noImageOnPasteboard
        #endif
    }
}
