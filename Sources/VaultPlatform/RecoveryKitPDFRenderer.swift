import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreText
import Foundation
import VaultCore

public enum RecoveryKitPDFError: Error, Equatable, Sendable, LocalizedError {
    case contextCreationFailed
    case emptyOutput

    public var errorDescription: String? {
        switch self {
        case .contextCreationFailed:
            "Could not initialize the PDF renderer."
        case .emptyOutput:
            "The generated recovery kit PDF was empty."
        }
    }
}

/// Renders a printable single-page US Letter (`612 × 792 pt`) offline Recovery Kit PDF
/// using cross-platform CoreGraphics, CoreText, and CoreImage.
public enum RecoveryKitPDFRenderer {
    public static let pageRect = CGRect(x: 0, y: 0, width: 612, height: 792)

    public static func render(_ material: RecoveryKitMaterial) throws -> Data {
        let mutableData = NSMutableData()
        guard let consumer = CGDataConsumer(data: mutableData as CFMutableData) else {
            throw RecoveryKitPDFError.contextCreationFailed
        }

        var mediaBox = pageRect
        let metadata: [CFString: Any] = [
            kCGPDFContextTitle: "VaultKeep Offline Recovery Kit",
            kCGPDFContextCreator: "VaultKeep",
            kCGPDFContextSubject: "Offline Recovery Kit (\(material.keyFingerprint))",
        ]
        guard let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, metadata as CFDictionary) else {
            throw RecoveryKitPDFError.contextCreationFailed
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let black = CGColor(colorSpace: colorSpace, components: [0.08, 0.09, 0.11, 1.0])!
        let muted = CGColor(colorSpace: colorSpace, components: [0.36, 0.38, 0.42, 1.0])!
        let border = CGColor(colorSpace: colorSpace, components: [0.76, 0.78, 0.82, 1.0])!
        let subtleFill = CGColor(colorSpace: colorSpace, components: [0.96, 0.965, 0.975, 1.0])!
        let warningFill = CGColor(colorSpace: colorSpace, components: [0.99, 0.96, 0.91, 1.0])!
        let warningBorder = CGColor(colorSpace: colorSpace, components: [0.76, 0.44, 0.06, 1.0])!
        let white = CGColor(colorSpace: colorSpace, components: [1.0, 1.0, 1.0, 1.0])!

        ctx.beginPDFPage(nil)

        // White paper background
        ctx.setFillColor(white)
        ctx.fill(pageRect)

        let margin: CGFloat = 48
        let contentWidth: CGFloat = pageRect.width - margin * 2 // 516 pt

        // MARK: Header
        drawText(
            "VaultKeep Offline Recovery Kit",
            in: CGRect(x: margin, y: 716, width: contentWidth, height: 28),
            fontName: "Helvetica-Bold",
            fontSize: 20,
            color: black,
            context: ctx
        )
        drawText(
            "Keep this sheet offline in a locked safe. Together with an encrypted vault backup, it restores access without your master password.",
            in: CGRect(x: margin, y: 690, width: contentWidth, height: 24),
            fontName: "Helvetica",
            fontSize: 9.5,
            color: muted,
            context: ctx
        )

        // Header divider
        ctx.setStrokeColor(border)
        ctx.setLineWidth(1)
        ctx.move(to: CGPoint(x: margin, y: 682))
        ctx.addLine(to: CGPoint(x: margin + contentWidth, y: 682))
        ctx.strokePath()

        // MARK: Metadata + QR Row
        let metaBox = CGRect(x: margin, y: 536, width: 368, height: 134)
        drawRoundedBox(metaBox, radius: 8, fill: subtleFill, stroke: border, lineWidth: 1, context: ctx)

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime]
        isoFormatter.timeZone = TimeZone(secondsFromGMT: 0)
        let timestampText = isoFormatter.string(from: material.createdAt)

        drawText("VAULT ID", in: CGRect(x: metaBox.minX + 14, y: 644, width: 340, height: 14),
                 fontName: "Helvetica-Bold", fontSize: 8.5, color: muted, context: ctx)
        drawText(material.vaultID.uuidString, in: CGRect(x: metaBox.minX + 14, y: 626, width: 340, height: 16),
                 fontName: "Courier-Bold", fontSize: 10.5, color: black, context: ctx)

        drawText("KEY FINGERPRINT", in: CGRect(x: metaBox.minX + 14, y: 602, width: 340, height: 14),
                 fontName: "Helvetica-Bold", fontSize: 8.5, color: muted, context: ctx)
        drawText(material.keyFingerprint, in: CGRect(x: metaBox.minX + 14, y: 584, width: 340, height: 16),
                 fontName: "Courier-Bold", fontSize: 12, color: black, context: ctx)

        drawText("GENERATED (UTC)", in: CGRect(x: metaBox.minX + 14, y: 560, width: 340, height: 14),
                 fontName: "Helvetica-Bold", fontSize: 8.5, color: muted, context: ctx)
        drawText(timestampText, in: CGRect(x: metaBox.minX + 14, y: 542, width: 340, height: 16),
                 fontName: "Courier", fontSize: 10, color: black, context: ctx)

        // QR Code Box
        let qrBox = CGRect(x: margin + contentWidth - 134, y: 536, width: 134, height: 134)
        drawRoundedBox(qrBox, radius: 8, fill: white, stroke: border, lineWidth: 1, context: ctx)
        if let qrImage = renderQRCodeImage(text: material.qrPayload) {
            ctx.saveGState()
            ctx.interpolationQuality = .none
            let qrRect = CGRect(x: qrBox.minX + 14, y: qrBox.minY + 22, width: 106, height: 106)
            ctx.draw(qrImage, in: qrRect)
            ctx.restoreGState()
        }
        drawText("Scan to Restore", in: CGRect(x: qrBox.minX + 8, y: qrBox.minY + 5, width: qrBox.width - 16, height: 13),
                 fontName: "Helvetica", fontSize: 8.5, color: muted, alignment: .center, context: ctx)

        // MARK: Recovery Key Code (VK1-...)
        drawText("1. Recovery Key Code", in: CGRect(x: margin, y: 504, width: contentWidth, height: 18),
                 fontName: "Helvetica-Bold", fontSize: 11.5, color: black, context: ctx)

        let codeBox = CGRect(x: margin, y: 448, width: contentWidth, height: 50)
        drawRoundedBox(codeBox, radius: 8, fill: subtleFill, stroke: border, lineWidth: 1, context: ctx)
        let codeLines = splitCodeIntoTwoLines(material.recoveryCode)
        drawText(codeLines.0, in: CGRect(x: codeBox.minX + 14, y: codeBox.minY + 26, width: codeBox.width - 28, height: 16),
                 fontName: "Courier-Bold", fontSize: 11.5, color: black, alignment: .center, context: ctx)
        drawText(codeLines.1, in: CGRect(x: codeBox.minX + 14, y: codeBox.minY + 8, width: codeBox.width - 28, height: 16),
                 fontName: "Courier-Bold", fontSize: 11.5, color: black, alignment: .center, context: ctx)

        // MARK: 27-Word Mnemonic Grid (3 columns × 9 rows)
        drawText("2. 27-Word Recovery Phrase", in: CGRect(x: margin, y: 416, width: contentWidth, height: 18),
                 fontName: "Helvetica-Bold", fontSize: 11.5, color: black, context: ctx)

        let gridBox = CGRect(x: margin, y: 210, width: contentWidth, height: 200)
        drawRoundedBox(gridBox, radius: 8, fill: white, stroke: border, lineWidth: 1, context: ctx)

        let columns = 3
        let rows = 9
        let cellWidth = gridBox.width / CGFloat(columns)
        let cellHeight = (gridBox.height - 12) / CGFloat(rows)

        // Subtle column dividers
        ctx.setStrokeColor(border)
        ctx.setLineWidth(0.5)
        for col in 1..<columns {
            let x = gridBox.minX + CGFloat(col) * cellWidth
            ctx.move(to: CGPoint(x: x, y: gridBox.minY + 8))
            ctx.addLine(to: CGPoint(x: x, y: gridBox.maxY - 8))
            ctx.strokePath()
        }

        for col in 0..<columns {
            for row in 0..<rows {
                let index = col * rows + row
                guard material.mnemonicWords.indices.contains(index) else { continue }
                let x = gridBox.minX + CGFloat(col) * cellWidth + 12
                let y = gridBox.maxY - 6 - CGFloat(row + 1) * cellHeight
                let numberText = String(format: "%02d.", index + 1)
                drawText(numberText, in: CGRect(x: x, y: y + 2, width: 24, height: cellHeight - 4),
                         fontName: "Courier", fontSize: 10, color: muted, context: ctx)
                drawText(material.mnemonicWords[index], in: CGRect(x: x + 26, y: y + 2, width: cellWidth - 44, height: cellHeight - 4),
                         fontName: "Courier-Bold", fontSize: 11, color: black, context: ctx)
            }
        }

        // MARK: Restore Instructions
        drawText("How to Restore Your Vault", in: CGRect(x: margin, y: 180, width: contentWidth, height: 18),
                 fontName: "Helvetica-Bold", fontSize: 11.5, color: black, context: ctx)

        let instructions = """
        1. Install VaultKeep on a trusted device and choose “Restore from backup…” on the welcome screen.
        2. Select your encrypted .vkbackup or .vaultkeep file (VaultKeep verifies its SHA-256 integrity locally).
        3. Choose “Recovery Key”, enter the VK1 code or 27-word phrase above, and set a new master password.
        """
        drawText(instructions, in: CGRect(x: margin, y: 114, width: contentWidth, height: 64),
                 fontName: "Helvetica", fontSize: 9.5, color: black, context: ctx)

        // MARK: Paper-Only Security Warning
        let warningBox = CGRect(x: margin, y: 48, width: contentWidth, height: 54)
        drawRoundedBox(warningBox, radius: 8, fill: warningFill, stroke: warningBorder, lineWidth: 1.25, context: ctx)
        drawText(
            "PAPER-ONLY SECURITY WARNING: Print this sheet and securely delete any temporary PDF copy. Never email, photograph, or store this recovery kit alongside cloud backups.",
            in: CGRect(x: warningBox.minX + 12, y: warningBox.minY + 8, width: warningBox.width - 24, height: warningBox.height - 16),
            fontName: "Helvetica-Bold",
            fontSize: 9.5,
            color: black,
            context: ctx
        )

        ctx.endPDFPage()
        ctx.closePDF()

        let result = mutableData as Data
        guard !result.isEmpty else {
            throw RecoveryKitPDFError.emptyOutput
        }
        return result
    }

    // MARK: Drawing Helpers

    private static func splitCodeIntoTwoLines(_ code: String) -> (String, String) {
        let parts = code.split(separator: "-")
        guard parts.count >= 12 else { return (code, "") }
        // Line 1: VK1 + first 5 groups; Line 2: remaining 6 groups (with leading hyphen indicator omitted for clarity)
        let line1 = parts[0...5].joined(separator: "-") + "-"
        let line2 = parts[6...].joined(separator: "-")
        return (line1, line2)
    }

    private static func renderQRCodeImage(text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        return CIContext().createCGImage(scaled, from: scaled.extent)
    }

    private static func drawRoundedBox(_ rect: CGRect, radius: CGFloat, fill: CGColor,
                                       stroke: CGColor, lineWidth: CGFloat, context ctx: CGContext) {
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(fill)
        ctx.fillPath()
        ctx.addPath(path)
        ctx.setStrokeColor(stroke)
        ctx.setLineWidth(lineWidth)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private static func drawText(_ text: String, in rect: CGRect, fontName: String,
                                 fontSize: CGFloat, color: CGColor,
                                 alignment: CTTextAlignment = .left, context ctx: CGContext) {
        let font = CTFontCreateWithName(fontName as CFString, fontSize, nil)
        var align = alignment
        var lineSpacing: CGFloat = 3
        let paragraphStyle = withUnsafePointer(to: &align) { alignPtr in
            withUnsafePointer(to: &lineSpacing) { spacingPtr in
                let settings: [CTParagraphStyleSetting] = [
                    CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: alignPtr),
                    CTParagraphStyleSetting(spec: .lineSpacingAdjustment, valueSize: MemoryLayout<CGFloat>.size, value: spacingPtr),
                ]
                return CTParagraphStyleCreate(settings, settings.count)
            }
        }
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraphStyle,
        ]
        let attributed = NSAttributedString(string: text, attributes: attributes)
        let framesetter = CTFramesetterCreateWithAttributedString(attributed as CFAttributedString)
        let path = CGPath(rect: rect, transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        ctx.saveGState()
        ctx.textMatrix = .identity
        CTFrameDraw(frame, ctx)
        ctx.restoreGState()
    }
}
