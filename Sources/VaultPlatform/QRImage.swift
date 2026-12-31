import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision
#if os(macOS)
import AppKit
#endif

/// An image the user gave to have its QR codes read. It is read in memory and kept nowhere.
public enum QRImage: Sendable {
    case data(Data)
    case file(URL)

    public static let pixelLimit = 50_000_000

    public enum Failure: Error {
        case tooLarge
        case notAnImage
    }

    /// The texts of the QR codes in the image. Blocks while it reads, so it is not for the main thread.
    public func texts() throws -> [String] {
        let accessed: URL? = if case .file(let url) = self, url.startAccessingSecurityScopedResource() { url } else { nil }
        defer { accessed?.stopAccessingSecurityScopedResource() }
        let source = switch self {
        case .data(let data): CGImageSourceCreateWithData(data as CFData, nil)
        case .file(let url): CGImageSourceCreateWithURL(url as CFURL, nil)
        }
        // The size comes from the header: a small file can hold an image that would fill the memory once decoded.
        guard let source, CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { throw Failure.notAnImage }
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow, pixels <= Self.pixelLimit else { throw Failure.tooLarge }
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { throw Failure.notAnImage }
        let orientation = (properties[kCGImagePropertyOrientation] as? UInt32)
            .flatMap(CGImagePropertyOrientation.init) ?? .up
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try VNImageRequestHandler(cgImage: image, orientation: orientation).perform([request])
        return (request.results ?? []).compactMap(\.payloadStringValue)
    }
}

#if os(macOS)
extension QRImage {
    /// Whether a pasteboard may hold an image, without reading it.
    public static func isOffered(on pasteboard: NSPasteboard) -> Bool {
        pasteboard.types?.contains { $0 == .fileURL || isImage($0) } == true
    }

    private static func isImage(_ type: NSPasteboard.PasteboardType) -> Bool {
        UTType(type.rawValue)?.conforms(to: .image) == true
    }

    /// The image a paste or a drop should read, or nil where the pasteboard is meant as text: copied text often comes
    /// with a picture of itself. A copied web image comes with its address, which is no one-time code.
    public init?(pasteboard: NSPasteboard) {
        let files = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        if let file = files?.first {
            guard UTType(filenameExtension: file.pathExtension)?.conforms(to: .image) == true else { return nil }
            self = .file(file)
            return
        }
        if let text = pasteboard.string(forType: .string)?.lowercased(),
           !text.hasPrefix("https://"), !text.hasPrefix("http://") { return nil }
        guard let type = pasteboard.types?.first(where: Self.isImage),
              let data = pasteboard.data(forType: type)
        else { return nil }
        self = .data(data)
    }
}
#endif
