#if os(macOS)
import CoreImage.CIFilterBuiltins
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import VaultCore
@testable import VaultPlatform

@MainActor
@Suite struct CodeTransferImportTests {
    private let folder = TemporaryVaultFolder()
    private let session: VaultSession
    private let transfer: CodeTransferImport

    init() async throws {
        try folder.saveExampleVault()
        session = folder.session()
        transfer = CodeTransferImport(session: session)
        try await session.unlock(password: TemporaryVaultFolder.password)
        transfer.open()
    }

    private var example: Credential { session.vault!.credentials.first { $0.title.value == "Example" }! }

    /// Two accounts, "Example:alice" and "Other:bob", as the transfer code holds them: made once, from the format.
    private func text(_ accounts: [(key: String, name: String, issuer: String)], count: UInt8 = 1, index: UInt8 = 0) -> String {
        func field(_ number: UInt8, _ bytes: Data) -> Data { Data([number << 3 | 2, UInt8(bytes.count)]) + bytes }
        var payload = Data()
        for account in accounts {
            payload += field(1, field(1, Base32.decode(account.key)!) + field(2, Data(account.name.utf8)) + field(3, Data(account.issuer.utf8))
                             + Data([4 << 3, 1, 5 << 3, 1, 6 << 3, 2]))
        }
        payload += Data([3 << 3, count, 4 << 3, index, 5 << 3, 9])
        return "otpauth-migration://offline?data=" + payload.base64EncodedString().addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
    }

    private func picture(_ text: String) -> @Sendable () async throws -> QRImage {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        let image = filter.outputImage!.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let page = image.composited(over: CIImage(color: .white).cropped(to: image.extent.insetBy(dx: -60, dy: -60)))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, CIContext().createCGImage(page, from: page.extent)!, nil)
        CGImageDestinationFinalize(destination)
        let png = data as Data
        return { .data(png) }
    }

    private func read(_ texts: String...) async {
        transfer.read(texts.map(picture))
        await transfer.task?.value
    }

    private let alice = (key: "JBSWY3DPEHPK3PXP", name: "Example:alice", issuer: "Example")
    private let bob = (key: "GEZDGNBVGY3TQOJQ", name: "bob", issuer: "Other")

    @Test func codesGoToTheLoginTheyFitAndToNewOnesInOneSaveAfterABackup() async throws {
        await read(text([alice, bob]))
        #expect(transfer.rows.map(\.target) == [.login(example.id), .newLogin])
        #expect(transfer.read == 1 && transfer.total == 1 && transfer.problems.isEmpty)
        let backups = try folder.store.backups().count
        #expect(try await transfer.save() == .saved(codes: 2))
        #expect(transfer.savedCodes == 2)
        #expect(try folder.store.backups().count == backups + 1)

        let other = folder.session()
        try await other.unlock(password: TemporaryVaultFolder.password)
        let saved = try #require(other.vault).credentials
        #expect(saved.count == 2)
        let login = try #require(saved.first { $0.title.value == "Example" }), new = try #require(saved.first { $0.title.value == "Other" })
        #expect(login.totpSecret.value.isSameCode(as: alice.key) && login.password.value == "secret")
        #expect(new.totpSecret.value.isSameCode(as: bob.key) && new.username.value == "bob")
    }

    @Test func aCodeThatIsSavedAlreadyIsLeftOut() async throws {
        try session.update(example.id, to: { var draft = CredentialDraft(example); draft.totpSecret = alice.key; return draft }())
        await read(text([alice]))
        #expect(transfer.rows.map(\.target) == [.leaveOut] && transfer.chosenCount == 0)
    }

    @Test func anotherCodeIsReplacedOnlyOnceTheUserAgreed() async throws {
        let old = "MFRGGZDFMZTWQ2LK"
        try session.update(example.id, to: { var draft = CredentialDraft(example); draft.totpSecret = old; return draft }())
        await read(text([alice]))
        #expect(transfer.rows.map(\.target) == [.leaveOut])
        transfer.choose(.login(example.id), for: 0)
        #expect(try await transfer.save() == .asksToReplace([example.id]))
        // Agreed to lose a code that is not the one it has by now.
        #expect(try await transfer.save(replacing: [example.id: bob.key]) == .asksToReplace([example.id]))
        #expect(example.totpSecret.value == old && transfer.savedCodes == nil)
        #expect(try await transfer.save(replacing: [example.id: old]) == .saved(codes: 1))
        #expect(example.totpSecret.value.isSameCode(as: alice.key))
    }

    @Test func twoCodesNeverGoToOneLogin() async throws {
        await read(text([alice, (key: bob.key, name: "alice", issuer: "Example")]))
        #expect(transfer.rows.map(\.target) == [.login(example.id), .leaveOut])
        transfer.choose(.login(example.id), for: 1)
        #expect(transfer.rows[1].target == .leaveOut)
    }

    @Test func aMissingPartIsCountedAndPicturesCanComeLater() async throws {
        await read(text([alice], count: 2, index: 1))
        #expect(transfer.read == 1 && transfer.total == 2)
        transfer.choose(.leaveOut, for: 0)
        await read(text([bob], count: 2), text([alice], count: 2, index: 1))
        #expect(transfer.read == 2 && transfer.total == 2 && transfer.problems == [.readBefore])
        // What was chosen for the first one stays.
        #expect(transfer.rows.map(\.target) == [.leaveOut, .newLogin])
    }

    @Test func picturesWithoutATransferCodeSayWhy() async throws {
        let whole = text([alice])
        await read("otpauth://totp/a?secret=JBSWY3DPEHPK3PXP", String(whole.dropLast(30)))
        #expect(transfer.rows.isEmpty && transfer.problems == [.otherCode, .damaged])
        transfer.read([{ .data(Data("no picture".utf8)) }])
        await transfer.task?.value
        #expect(transfer.problems == [.notAnImage])
    }

    @Test func aLockForgetsEverything() async throws {
        await read(text([alice]))
        session.lock()
        #expect(!transfer.isOpen && transfer.rows.isEmpty && transfer.total == 0)
        transfer.open()
        #expect(!transfer.isOpen)
    }

    @Test func aLoginDeletedMeanwhileStopsTheWholeSave() async throws {
        await read(text([alice, bob]))
        try session.delete(example.id)
        #expect(try await transfer.save() == .vaultChanged)
        #expect(session.vault?.credentials.isEmpty == true && transfer.savedCodes == nil)
    }
}
#endif
