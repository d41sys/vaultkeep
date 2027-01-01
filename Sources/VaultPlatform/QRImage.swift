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
    /// Pixels that are in memory already, such as a picture of a window.
    case picture(CGImage)

    public static let pixelLimit = 50_000_000

    public enum Failure: Error {
        case tooLarge
        case notAnImage
    }

    /// The texts of the QR codes in the image. Blocks while it reads, so it is not for the main thread.
    public func texts() throws -> [String] {
        let accessed: URL? = if case .file(let url) = self, url.startAccessingSecurityScopedResource() { url } else { nil }
        defer { accessed?.stopAccessingSecurityScopedResource() }
        let source: CGImageSource?
        switch self {
        case .data(let data): source = CGImageSourceCreateWithData(data as CFData, nil)
        case .file(let url): source = CGImageSourceCreateWithURL(url as CFURL, nil)
        case .picture(let picture): return try Self.texts(in: picture, orientation: .up)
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
        return try Self.texts(in: image, orientation: orientation)
    }

    private static func texts(in image: CGImage, orientation: CGImagePropertyOrientation) throws -> [String] {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try VNImageRequestHandler(cgImage: image, orientation: orientation).perform([request])
        return (request.results ?? []).compactMap(\.payloadStringValue)
    }
}

#if os(macOS)
extension QRImage {
    private enum Offer {
        case file(URL)
        case data(NSPasteboard.PasteboardType)
    }

    /// Whether the pasteboard has a file or an image, told by its types alone: reading anything else of the clipboard
    /// before the user pastes can raise the system's question whether the app may.
    public static func mayHoldImage(_ pasteboard: NSPasteboard) -> Bool {
        pasteboard.types?.contains { $0 == .fileURL || isImage($0) } == true
    }

    private static func isImage(_ type: NSPasteboard.PasteboardType) -> Bool {
        UTType(type.rawValue)?.conforms(to: .image) == true
    }

    /// Whether a drop from this pasteboard should read an image. The image itself is not loaded.
    public static func isOffered(on pasteboard: NSPasteboard) -> Bool {
        offer(on: pasteboard) != nil
    }

    /// The image a paste or a drop should read, or nil where the pasteboard is meant as text.
    public init?(pasteboard: NSPasteboard) {
        switch Self.offer(on: pasteboard) {
        case .file(let file): self = .file(file)
        case .data(let type):
            guard let data = pasteboard.data(forType: type) else { return nil }
            self = .data(data)
        case nil: return nil
        }
    }

    /// Copied text often comes with a picture of itself, and a copied web image with its address. Only the first is
    /// meant as text.
    private static func offer(on pasteboard: NSPasteboard) -> Offer? {
        let files = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        if let file = files?.first {
            return UTType(filenameExtension: file.pathExtension)?.conforms(to: .image) == true ? .file(file) : nil
        }
        if let text = pasteboard.string(forType: .string), !isAddress(text, of: pasteboard) { return nil }
        return pasteboard.types?.first(where: isImage).map(Offer.data)
    }

    /// Whether the text only says where the image on the pasteboard is from. A set-up link never does.
    private static func isAddress(_ text: String, of pasteboard: NSPasteboard) -> Bool {
        // A `data:` address holds the whole image, so only its start is looked at.
        let start = text.prefix(10).lowercased()
        if start.hasPrefix("otpauth:") || start.hasPrefix("steam:") { return false }
        return ["http:", "https:", "data:", "blob:"].contains(where: start.hasPrefix)
            || text == pasteboard.string(forType: .URL)
    }
}
#endif
