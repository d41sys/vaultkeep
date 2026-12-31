import AppKit
import CoreImage.CIFilterBuiltins
import ImageIO
import Testing
import UniformTypeIdentifiers
import VaultCore
@testable import VaultPlatform

// MARK: Images

private let first = "otpauth://totp/Example:alice?secret=JBSWY3DPEHPK3PXP&issuer=Example"
private let second = "otpauth://totp/Other:bob?secret=GEZDGNBVGY3TQOJQ&issuer=Other"

private func qr(_ text: String, ink: CGFloat, paper: CGFloat) -> CGImage {
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(text.utf8)
    let colors = CIFilter.falseColor()
    colors.inputImage = filter.outputImage!.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
    colors.color0 = CIColor(red: ink, green: ink, blue: ink)
    colors.color1 = CIColor(red: paper, green: paper, blue: paper)
    let output = colors.outputImage!
    return CIContext().createCGImage(output, from: output.extent)!
}

/// The codes side by side on a page, as in a screenshot.
private func page(_ texts: [String], degrees: Double = 0, ink: CGFloat = 0, paper: CGFloat = 1) -> CGImage {
    let codes = texts.map { qr($0, ink: ink, paper: paper) }
    let side = codes.map(\.width).max() ?? 200
    let width = max(texts.count, 1) * (side + 120) + 120, height = side + 240
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(red: paper, green: paper, blue: paper, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    for (index, code) in codes.enumerated() {
        context.saveGState()
        context.translateBy(x: CGFloat(120 + index * (side + 120) + side / 2), y: CGFloat(height / 2))
        context.rotate(by: degrees * .pi / 180)
        context.draw(code, in: CGRect(x: -code.width / 2, y: -code.height / 2, width: code.width, height: code.height))
        context.restoreGState()
    }
    return context.makeImage()!
}

private func png(_ image: CGImage) -> Data {
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image, nil)
    CGImageDestinationFinalize(destination)
    return data as Data
}

/// A blank page of that size, which compresses to next to nothing.
private func png(width: Int, height: Int) -> Data {
    png(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!.makeImage()!)
}

// MARK: Tests

@Suite struct QRImageTests {
    private func codes(in data: Data) throws -> [String] {
        try CodeSetup.choices(in: QRImage.data(data).texts()).map(\.link)
    }

    @Test func readsOneCodeFromDataAndFromAFile() throws {
        #expect(try codes(in: png(page([first]))) == [first])
        let file = FileManager.default.temporaryDirectory.appending(path: "qr-\(UUID().uuidString).png")
        try png(page([first])).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(try QRImage.file(file).texts() == [first])
    }

    @Test func readsSeveralCodes() throws {
        #expect(try Set(codes(in: png(page([first, second])))) == [first, second])
    }

    @Test func findsNoCodeInABlankPage() throws {
        #expect(try QRImage.data(png(page([]))).texts().isEmpty)
    }

    @Test(arguments: [
        ("otpauth://hotp/a?secret=JBSWY3DPEHPK3PXP&counter=1", CodeSetup.Refusal.counterBased),
        ("otpauth-migration://offline?data=CjEKCkhlbGxvId6tvu8SGEV4YW1wbGU6YWxpY2U%3D", .transfer),
    ])
    func saysWhyACodeInAnImageCannotBeUsed(text: String, refusal: CodeSetup.Refusal) throws {
        #expect(throws: refusal) { try codes(in: png(page([text]))) }
    }

    @Test(arguments: [90.0, 180, 12])
    func readsARotatedScreenshot(degrees: Double) throws {
        #expect(try codes(in: png(page([first], degrees: degrees))) == [first])
    }

    @Test func readsALowContrastScreenshot() throws {
        #expect(try codes(in: png(page([first], degrees: 3, ink: 0.45, paper: 0.7))) == [first])
    }

    @Test func refusesAnImageOfMoreThan50Megapixels() throws {
        let large = png(width: 10_000, height: 5001)
        #expect(large.count < 1_000_000)
        #expect(throws: QRImage.Failure.tooLarge) { try QRImage.data(large).texts() }
        #expect(try QRImage.data(png(width: 10_000, height: 5000)).texts().isEmpty)
    }

    @Test func refusesADamagedFile() {
        let whole = png(page([first]))
        for data in [Data(), Data("not an image".utf8), whole.prefix(40)] {
            #expect(throws: QRImage.Failure.notAnImage) { try QRImage.data(data).texts() }
        }
        // ImageIO gives what is left of a picture that was cut off, and that holds no whole code.
        #expect(((try? QRImage.data(whole.prefix(whole.count / 2)).texts()) ?? []).isEmpty)
    }
}

private final class UnaskedImage: NSObject, NSPasteboardTypeOwner {
    private(set) var wasAsked = false
    func pasteboard(_ sender: NSPasteboard, provideDataForType type: NSPasteboard.PasteboardType) { wasAsked = true }
}

// NSPasteboard is not safe to use from two threads, and tests otherwise run side by side.
@MainActor
@Suite struct QRPasteboardTests {
    /// A pasteboard of its own, never the user's.
    private func pasteboard(_ contents: [(NSPasteboard.PasteboardType, Data)]) -> NSPasteboard {
        let pasteboard = NSPasteboard.withUniqueName()
        pasteboard.declareTypes(contents.map(\.0), owner: nil)
        for (type, data) in contents { pasteboard.setData(data, forType: type) }
        return pasteboard
    }

    private func reads(_ contents: [(NSPasteboard.PasteboardType, Data)]) -> Bool {
        let pasteboard = pasteboard(contents)
        defer { pasteboard.releaseGlobally() }
        return QRImage(pasteboard: pasteboard) != nil
    }

    @Test func takesAScreenshotAndACopiedImage() {
        let image = png(page([first]))
        #expect(reads([(.png, image)]))
        #expect(reads([(.png, image), (.string, Data("https://example.com/qr.png".utf8))]))
        #expect(reads([(.fileURL, Data("file:///tmp/Screenshot.png".utf8)), (.string, Data("Screenshot.png".utf8))]))
    }

    @Test(arguments: [
        "http://example.com/qr.png", "HTTPS://example.com/qr.png", "data:image/png;base64,iVBORw0KGgo=",
        "blob:https://example.com/6f1c2a9e-1b7d-4c43-9d55-2d3f0a9b8c11",
    ])
    func takesAWebImageCopiedWithItsAddress(address: String) {
        #expect(reads([(.png, png(page([first]))), (.string, Data(address.utf8))]))
    }

    @Test func takesAnImageWhoseTextIsItsURL() {
        let address = Data("file-service://images/1".utf8)
        #expect(reads([(.tiff, png(page([first]))), (.URL, address), (.string, address)]))
    }

    @Test(arguments: [first, "steam://JBSWY3DPEHPK3PXP"])
    func pastesASetUpLinkThatComesWithAPicture(link: String) {
        #expect(!reads([(.png, png(page([first]))), (.URL, Data(link.utf8)), (.string, Data(link.utf8))]))
    }

    /// A drag asks again and again, so the answer must not need the picture itself.
    @Test func knowsThatItHoldsAnImageWithoutItsData() {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let owner = UnaskedImage()
        pasteboard.declareTypes([.png], owner: owner)
        #expect(QRImage.isOffered(on: pasteboard))
        #expect(!owner.wasAsked)
    }

    /// The Edit menu asks this each time it opens, and the clipboard's contents are not to be read for that.
    @Test func enablesPasteFromTheTypesAlone() {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let owner = UnaskedImage()
        pasteboard.declareTypes([.png, .string, .URL], owner: owner)
        #expect(QRImage.mayHoldImage(pasteboard))
        #expect(!owner.wasAsked)
        pasteboard.declareTypes([.string], owner: owner)
        #expect(!QRImage.mayHoldImage(pasteboard))
        #expect(!owner.wasAsked)
    }

    @Test func leavesTextToThePaste() {
        let image = png(page([first]))
        #expect(!reads([(.string, Data("JBSWY3DPEHPK3PXP".utf8))]))
        // Copied text often comes with a picture of itself.
        #expect(!reads([(.string, Data(first.utf8)), (.png, image)]))
        // A data address alone, with no picture, is pasted like any text.
        #expect(!reads([(.string, Data("data:text/plain,abc".utf8))]))
        // A file that is no image comes with its icon.
        #expect(!reads([(.fileURL, Data("file:///tmp/notes.txt".utf8)), (.tiff, image)]))
    }
}

@MainActor
@Suite struct CodeImageImportTests {
    private func unlocked(_ folder: TemporaryVaultFolder) async throws -> VaultSession {
        try folder.saveExampleVault()
        let session = folder.session()
        try await session.unlock(password: TemporaryVaultFolder.password)
        return session
    }

    /// Reads `images` after running `meanwhile`, and returns what was found.
    private func read(_ data: Data, with reading: CodeImageImport, meanwhile: () -> Void = {}) async -> [String] {
        var found: [String] = []
        reading.read({ .data(data) }) { found.append($0.link) }
        let task = reading.task
        meanwhile()
        await task?.value
        return found
    }

    @Test func givesTheOneCodeOrOffersSeveral() async throws {
        let folder = TemporaryVaultFolder()
        let reading = CodeImageImport(session: try await unlocked(folder))
        #expect(await read(png(page([first])), with: reading) == [first])
        #expect(reading.state == .idle)
        #expect(await read(png(page([first, second])), with: reading).isEmpty)
        guard case .choosing(let codes) = reading.state else { Issue.record("\(reading.state)"); return }
        #expect(Set(codes.map(\.link)) == [first, second])
    }

    @Test func saysWhatIsWrong() async throws {
        let folder = TemporaryVaultFolder()
        let reading = CodeImageImport(session: try await unlocked(folder))
        for (data, problem) in [(png(page([])), CodeImageImport.Problem.noCode(.notACode)),
                                (png(width: 10_000, height: 6000), .tooLarge),
                                (Data("x".utf8), .notAnImage)] {
            #expect(await read(data, with: reading).isEmpty)
            #expect(reading.state == .failed(problem))
        }
    }

    @Test func replacingAsksAlsoForACodeThatArrivedWhileTheEditorWasOpen() async throws {
        let folder = TemporaryVaultFolder()
        let session = try await unlocked(folder)
        let reading = CodeImageImport(session: session)
        let login = try #require(session.vault?.credentials.first)
        let code = try CodeSetup(first)
        #expect(!reading.wouldReplaceACode(with: code, field: "", opened: "", login: login.id))
        var synced = CredentialDraft(login)
        synced.totpSecret = second
        try session.update(login.id, to: synced)
        #expect(reading.wouldReplaceACode(with: code, field: "", opened: "", login: login.id))
        #expect(reading.wouldReplaceACode(with: code, field: second, opened: "", login: nil))
        #expect(reading.wouldReplaceACode(with: code, field: "", opened: second, login: nil))
        #expect(!reading.wouldReplaceACode(with: try CodeSetup(second), field: "", opened: second, login: login.id))
    }

    @Test func aCodeIsPendingWhileItIsReadOrStillToBeChosen() async throws {
        let folder = TemporaryVaultFolder()
        let reading = CodeImageImport(session: try await unlocked(folder))
        reading.read({ .data(png(page([first, second]))) }) { _ in }
        #expect(reading.isPending)
        await reading.task?.value
        #expect(reading.isPending)
        reading.cancel()
        #expect(!reading.isPending)
        _ = await read(Data("x".utf8), with: reading)
        #expect(!reading.isPending)
    }

    @Test func aClosedEditorGetsNothing() async throws {
        let folder = TemporaryVaultFolder()
        let reading = CodeImageImport(session: try await unlocked(folder))
        #expect(await read(png(page([first])), with: reading) { reading.cancel() }.isEmpty)
        #expect(reading.state == .idle)
    }

    @Test func aLockDropsTheResult() async throws {
        let folder = TemporaryVaultFolder()
        let session = try await unlocked(folder)
        let reading = CodeImageImport(session: session)
        #expect(await read(png(page([first])), with: reading) { session.lock() }.isEmpty)
        #expect(reading.state == .idle)
    }
}
