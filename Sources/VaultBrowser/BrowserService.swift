import Foundation
import VaultCore

/// Implemented by the app. The vault never leaves the main actor.
@MainActor
public protocol BrowserVaultProvider: AnyObject {
    /// The open vault, or nil while locked.
    var vault: UnlockedVault? { get }
    /// Called after the service added or edited a credential, and again when the browser repeats a login while the
    /// vault has unsaved changes; the app persists and syncs.
    func vaultDidChange() throws
    /// Stores a password generated for `site` (an origin, or empty) in the vault file. Throws if it is not on disk.
    func keepGeneratedPassword(_ password: String, site: String) throws
    /// Puts `secret` on the clipboard, protected like a copy made in the app. False if that failed.
    func copy(_ secret: String) -> Bool
}

/// A browser extension the user approved. `key` is the shared HMAC key; store it like a secret.
public struct BrowserClient: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var key: Data
    public var associatedAt: Date

    public init(id: String, name: String, key: Data, associatedAt: Date) {
        self.id = id; self.name = name; self.key = key; self.associatedAt = associatedAt
    }
}

public struct BrowserAssociationRequest: Equatable, Sendable {
    public var clientID: String
    public var name: String
    /// Six digits the extension shows too, made from `clientID` and the new key. A program that does not know the
    /// browser's key cannot tell what they are, so its request matches the browser's window only by chance.
    public var code: String

    public init(clientID: String, name: String, key: Data) {
        self.clientID = clientID; self.name = name
        code = BrowserRequest.connectCode(clientID: clientID, key: key)
    }
}

/// What the app shows before a login submitted in the browser is written to the vault.
public struct BrowserSaveRequest: Identifiable, Sendable {
    public let id = UUID()
    /// URL of the page the login was submitted on.
    public var url: String
    /// Proposed new credential: title is the site, one URL (the page's origin), username and password.
    public var draft: CredentialDraft
    /// Existing logins this one may be a change to; offer to update one of them instead.
    public var duplicates: [Credential]
    /// Whether the browser can keep a `never` answer.
    public var offersNever = false

    /// The login the prompt may offer to update without being asked.
    public var preselected: UUID? { duplicates.onlyLogin(for: draft, on: url)?.id }
}

/// What a save prompt holds: the submitted login, with what the user has changed in it.
public struct BrowserSaveForm: Sendable {
    public private(set) var request: BrowserSaveRequest
    public var draft: CredentialDraft
    public var updateTarget: UUID?
    private var keepsTyped = false

    public init(_ request: BrowserSaveRequest) {
        self.request = request
        draft = request.draft
        updateTarget = request.preselected
    }

    /// The browser submitted the same login again. Its password takes the place of the older one, but not of one that
    /// the user typed here.
    public mutating func take(_ newer: BrowserSaveRequest) {
        keepsTyped = !draft.password.hasSameBytes(as: request.draft.password)
        request = newer
        if !keepsTyped { useNewerPassword() }
        if !newer.duplicates.contains(where: { $0.id == updateTarget }) { updateTarget = newer.preselected }
    }

    /// Whether the field holds what the user typed and the page has submitted another password since.
    public var hasNewerPassword: Bool { keepsTyped && !draft.password.hasSameBytes(as: request.draft.password) }

    public mutating func useNewerPassword() {
        draft.password = request.draft.password
        keepsTyped = false
    }
}

public enum BrowserSaveDecision: Equatable, Sendable {
    /// Add a new credential, possibly edited by the user.
    case save(CredentialDraft)
    /// Put this username and password (the submitted ones, possibly corrected by the user) and the page's site
    /// into this existing credential. An empty username leaves the credential's own.
    case update(UUID, username: String, password: String)
    case decline
    /// The vault locked before the user answered.
    case locked
    /// The same login was submitted again, and the prompt now asks about that.
    case superseded
    /// The browser is to stop asking on this site. Nothing is saved.
    case never
}

/// What the app shows when the user asks to add the page's site to a login, or to note how they sign in there.
public struct BrowserAddSiteRequest: Equatable, Sendable {
    /// Origin of the page, which is what gets added.
    public var url: String
    /// The saved domain that the page's only looks like.
    public var original: String?
}

/// How the user says they sign in to a site, when it is not with a password.
public struct BrowserProvider: Equatable, Sendable {
    /// "Google".
    public var name: String
    /// The address or name of the account there; may be empty.
    public var account: String

    public init(name: String, account: String) {
        self.name = name; self.account = account
    }
}

/// What the app shows before a page gets a card.
public struct BrowserCardRequest: Sendable {
    /// Origin of the page.
    public var url: String
    public var card: Credential
    /// Whether the page has a field for the security code and the card has one.
    public var offersCode: Bool
}

public enum BrowserCardDecision: Equatable, Sendable {
    case fill(includingCode: Bool)
    case decline
}

/// What the app shows when the browser itself would ask for a username and password.
public struct BrowserSignInRequest: Sendable {
    /// Origin of the page.
    public var url: String
    /// The logins that may be filled there, the closest first. Never empty.
    public var logins: [Credential]

    /// Without that, others on the network can read what is sent there.
    public var isEncrypted: Bool { url.hasPrefix("https:") }
    /// Whether the address is one that each network gives to a device of its own, such as a router.
    public var isOnLocalNetwork: Bool { URLMatcher.site(url).map { URLMatcher.isLocal($0.host) } ?? false }
}

/// App-side handler for extension requests. Authenticates every request (known client, HMAC, timestamp within
/// `maxClockSkew`, unseen nonce) before touching the vault, and signs every successful response.
@MainActor
public final class BrowserService {
    public static let maxClockSkew: TimeInterval = 60

    public private(set) var clients: [BrowserClient]

    public static let passwordLengthRange = 8...PasswordGenerator.maxLength
    public static let defaultPasswordLength = 20
    public static let passwordWordsRange = 3...12

    private let provider: any BrowserVaultProvider
    private let approveAssociation: @MainActor (BrowserAssociationRequest) async -> Bool
    private let confirmSave: @MainActor (BrowserSaveRequest) async -> BrowserSaveDecision
    private let chooseLogin: @MainActor (BrowserAddSiteRequest) async -> UUID?
    private let confirmCard: @MainActor (BrowserCardRequest) async -> BrowserCardDecision
    private let chooseProvider: @MainActor (BrowserAddSiteRequest) async -> BrowserProvider?
    private let chooseSignIn: @MainActor (BrowserSignInRequest) async -> UUID?
    private let showPrompt: @MainActor () -> Void
    private let onUse: @MainActor (UUID) -> Void
    private let clientsDidChange: @MainActor ([BrowserClient]) -> Void
    private let now: () -> Date
    /// clientID -> nonce -> request timestamp, kept until the timestamp is too old to pass the freshness check.
    private var seenNonces: [String: [String: Int64]] = [:]
    private var associationPending = false
    /// A window that adds a site or a provider, or one that asks about a card or a sign-in is open.
    private var itemPromptPending = false
    private struct OpenSave {
        let id = UUID()
        let clientID: String, origin: String, username: String

        func isSameLogin(as other: OpenSave) -> Bool {
            clientID == other.clientID && origin == other.origin && username.hasSameBytes(as: other.username)
        }
    }
    /// The save that the open save prompt asks about.
    private var openSave: OpenSave?

    /// - Parameters:
    ///   - clients: previously approved clients, as last passed to `clientsDidChange`.
    ///   - approveAssociation: asks the user whether to trust a new extension install. Its task is cancelled when
    ///     the browser stops waiting.
    ///   - confirmSave: asks the user whether to save or update a submitted login. Called again while the prompt is open
    ///     if the same login is submitted again: the prompt then asks about that, and the first call ends as `superseded`.
    ///   - chooseLogin: asks the user which login gets the page's site; nil if they choose none.
    ///   - confirmCard: asks the user whether the page may have a card, each time.
    ///   - chooseProvider: asks the user with what they sign in to the page's site; nil if they do not say.
    ///   - chooseSignIn: asks the user which login the browser signs in with; nil if none. Its task is cancelled when the
    ///     browser stops waiting.
    ///   - showPrompt: brings the open window to the front, for someone who asks again.
    ///   - clientsDidChange: persist the list (Keychain); called after an approval or revocation.
    public init(provider: any BrowserVaultProvider,
                clients: [BrowserClient] = [],
                approveAssociation: @escaping @MainActor (BrowserAssociationRequest) async -> Bool,
                confirmSave: @escaping @MainActor (BrowserSaveRequest) async -> BrowserSaveDecision,
                chooseLogin: @escaping @MainActor (BrowserAddSiteRequest) async -> UUID? = { _ in nil },
                confirmCard: @escaping @MainActor (BrowserCardRequest) async -> BrowserCardDecision = { _ in .decline },
                chooseProvider: @escaping @MainActor (BrowserAddSiteRequest) async -> BrowserProvider? = { _ in nil },
                chooseSignIn: @escaping @MainActor (BrowserSignInRequest) async -> UUID? = { _ in nil },
                showPrompt: @escaping @MainActor () -> Void = {},
                onUse: @escaping @MainActor (UUID) -> Void = { _ in },
                clientsDidChange: @escaping @MainActor ([BrowserClient]) -> Void = { _ in },
                now: @escaping () -> Date = Date.init) {
        self.provider = provider; self.clients = clients
        self.approveAssociation = approveAssociation; self.confirmSave = confirmSave
        self.chooseLogin = chooseLogin; self.confirmCard = confirmCard; self.chooseSignIn = chooseSignIn
        self.chooseProvider = chooseProvider
        self.showPrompt = showPrompt; self.onUse = onUse; self.clientsDidChange = clientsDidChange; self.now = now
    }

    public func revoke(clientID: String) {
        guard clients.contains(where: { $0.id == clientID }) else { return }
        clients.removeAll { $0.id == clientID }
        clientsDidChange(clients)
    }

    /// Wire entry point: JSON request in, JSON response out.
    public func handle(message: Data) async -> Data {
        let response: BrowserResponse
        if let request = try? JSONDecoder().decode(BrowserRequest.self, from: message) {
            response = await handle(request)
        } else {
            response = .failure(.badRequest)
        }
        return response.encoded()
    }

    public func handle(_ request: BrowserRequest) async -> BrowserResponse {
        guard request.isWellFormed else { return .failure(.badRequest) }
        let key: Data
        var association: BrowserPayload.Associate?
        if request.action == .associate {
            guard let p = try? decode(BrowserPayload.Associate.self, request.payload),
                  let k = Data(base64Encoded: p.key), k.count == 32,
                  Self.isName(p.name)
            else { return .failure(.badRequest) }
            key = k
            association = p
        } else {
            guard let client = clients.first(where: { $0.id == request.clientID }) else { return .failure(.unknownClient) }
            key = client.key
        }
        guard request.hasValidMAC(key: key) else { return .failure(.badMAC) }

        let nowMillis = Int64((now().timeIntervalSince1970 * 1000).rounded())
        let skew = Int64(Self.maxClockSkew * 1000)
        guard request.timestamp >= nowMillis - skew, request.timestamp <= nowMillis + skew else {
            return .failure(.staleRequest)
        }
        for (client, nonces) in seenNonces {
            let live = nonces.filter { $0.value >= nowMillis - skew }
            seenNonces[client] = live.isEmpty ? nil : live
        }
        guard seenNonces[request.clientID]?[request.nonce] == nil else { return .failure(.replayedNonce) }
        seenNonces[request.clientID, default: [:]][request.nonce] = request.timestamp

        do throws(BrowserErrorCode) {
            switch request.action {
            case .associate:
                return .success(try await associate(request.clientID, association!, key: key), nonce: request.nonce, key: key)
            case .status:
                let state: BrowserResult.Status.State = provider.vault == nil ? .locked : .unlocked
                return .success(BrowserResult.Status(state: state), nonce: request.nonce, key: key)
            case .getLogins:
                return .success(try logins(try decode(BrowserPayload.Logins.self, request.payload)), nonce: request.nonce, key: key)
            case .getTOTP:
                return .success(try totp(try decode(BrowserPayload.TOTP.self, request.payload)), nonce: request.nonce, key: key)
            case .saveLogin:
                return .success(try await save(try decode(BrowserPayload.SaveLogin.self, request.payload), for: request.clientID),
                                nonce: request.nonce, key: key)
            case .generatePassword:
                return .success(try generate(try decode(BrowserPayload.GeneratePassword.self, request.payload)),
                                nonce: request.nonce, key: key)
            case .copy:
                return .success(try copy(try decode(BrowserPayload.Copy.self, request.payload)),
                                nonce: request.nonce, key: key)
            case .addSite:
                return .success(try await addSite(try decode(BrowserPayload.AddSite.self, request.payload), for: request.clientID),
                                nonce: request.nonce, key: key)
            case .addProvider:
                return .success(try await addProvider(try decode(BrowserPayload.AddProvider.self, request.payload), for: request.clientID),
                                nonce: request.nonce, key: key)
            case .checkSite:
                return .success(try checkSite(try decode(BrowserPayload.CheckSite.self, request.payload)),
                                nonce: request.nonce, key: key)
            case .getCards:
                return .success(try cards(try decode(BrowserPayload.Cards.self, request.payload)), nonce: request.nonce, key: key)
            case .fillCard:
                return .success(try await fillCard(try decode(BrowserPayload.FillCard.self, request.payload), for: request.clientID),
                                nonce: request.nonce, key: key)
            case .usedLogin:
                let used = try decode(BrowserPayload.UsedLogin.self, request.payload)
                onUse(try fillable(used.id, on: used.url).id)
                return .success(BrowserResult.Noted(), nonce: request.nonce, key: key)
            case .signIn:
                return .success(try await signIn(try decode(BrowserPayload.SignIn.self, request.payload), for: request.clientID),
                                nonce: request.nonce, key: key)
            case .showPrompt:
                if hasPrompt { showPrompt() }
                return .success(BrowserResult.Shown(), nonce: request.nonce, key: key)
            }
        } catch {
            return .failure(error)
        }
    }

    // MARK: Actions

    private func associate(_ clientID: String, _ p: BrowserPayload.Associate,
                           key: Data) async throws(BrowserErrorCode) -> BrowserResult.Associate {
        guard provider.vault != nil else { throw .locked }
        if clients.contains(where: { $0.id == clientID && $0.key == key }) { return .init(clientID: clientID) }
        // Its window would cover a login prompt, and closing it would answer both. Any program of the user can send
        // this request, so it brings nothing forward.
        guard !hasPrompt else { throw .busy }
        associationPending = true
        defer { associationPending = false }
        let approved = await approveAssociation(BrowserAssociationRequest(clientID: clientID, name: p.name, key: key))
        // The vault may have locked, or the browser stopped waiting, while the user was asked.
        guard provider.vault != nil else { throw .locked }
        guard approved, !Task.isCancelled else { throw .denied }
        clients.removeAll { $0.id == clientID }
        clients.append(BrowserClient(id: clientID, name: p.name, key: key, associatedAt: now()))
        clientsDidChange(clients)
        return .init(clientID: clientID)
    }

    private func logins(_ p: BrowserPayload.Logins) throws(BrowserErrorCode) -> BrowserResult.Logins {
        guard Self.webOrigin(p.url) != nil else { throw .badRequest }
        guard let vault = provider.vault else { throw .locked }
        return .init(logins: vault.credentials(matching: p.url).map {
            .init(id: $0.id, title: $0.title.value, username: $0.username.value, password: $0.password.value,
                  hasTOTP: TOTP($0.totpSecret.value) != nil, provider: $0.signInProvider)
        })
    }

    private func totp(_ p: BrowserPayload.TOTP) throws(BrowserErrorCode) -> BrowserResult.TOTP {
        guard let totp = TOTP(try fillable(p.id, on: p.url).totpSecret.value) else { throw .notFound }
        let date = now()
        onUse(p.id)
        return .init(code: totp.code(at: date), remaining: totp.remaining(at: date))
    }

    /// The password is in the vault file before the browser gets it, so it is not lost if the login is never saved.
    private func generate(_ p: BrowserPayload.GeneratePassword) throws(BrowserErrorCode) -> BrowserResult.GeneratedPassword {
        var site = ""
        if let url = p.url {
            guard let origin = Self.webOrigin(url) else { throw .badRequest }
            site = origin
        }
        guard provider.vault != nil else { throw .locked }
        let length = min(max(p.length ?? Self.defaultPasswordLength, Self.passwordLengthRange.lowerBound),
                         Self.passwordLengthRange.upperBound)
        var (options, ignored) = Self.passwordOptions(length: length, url: p.url, page: p.rules)
        var result = BrowserResult.GeneratedPassword(rulesIgnored: ignored)
        let password: String
        do {
            if let words = p.choices?.words, p.rules == nil, p.url.flatMap({ PasswordRules.listed(for: $0) }) == nil {
                let count = min(max(words, Self.passwordWordsRange.lowerBound), Self.passwordWordsRange.upperBound)
                // As the app makes them unless told otherwise: many sites want a capital letter and a digit.
                password = try PasswordGenerator.passphrase(.init(wordCount: count, capitalize: true, includeDigit: true))
                result.choicesKept = true
            } else {
                if let choices = p.choices {
                    let chosen = options.choosing(symbols: choices.symbols ?? true, lookAlikes: choices.lookAlikes ?? true)
                    options = chosen.options
                    result.choicesKept = chosen.isKept && choices.words == nil
                }
                password = try PasswordGenerator.password(options)
                if options.length != length { result.length = options.length }
            }
        } catch { throw .badRequest }
        do { try provider.keepGeneratedPassword(password, site: site) } catch { throw .saveFailed }
        result.password = password
        guard p.copy == true else { return result }
        guard provider.copy(password) else { throw .copyFailed }
        result.password = nil
        return result
    }

    /// The options for a new password, and whether rules of the page were ignored as untrustworthy; nil if it stated
    /// none. The listed rules of the site at `url` win over the page's.
    private static func passwordOptions(length: Int, url: String?,
                                        page: BrowserPayload.PageRules?) -> (PasswordOptions, ignored: Bool?) {
        let listed = url.flatMap { PasswordRules.listed(for: $0) }
        let usual = PasswordOptions(length: length)
        if listed == nil && page == nil { return (usual, nil) }
        var text = page?.passwordRules ?? ""
        let tooLong = page?.tooLong == true || text.utf16.count > BrowserPayload.PageRules.maxTextLength
        if tooLong { text = "" }
        var rules = PasswordRules(parsing: text)
        if let n = page?.minLength { rules.minLength = max(rules.minLength ?? n, n) }
        if let n = page?.maxLength { rules.maxLength = min(rules.maxLength ?? n, n) }
        if let listed {
            let result = listed.listedOptions(preferredLength: length, page: rules)
            // Rules too long to read matter only where the list leaves the characters or the maximum to the page.
            let unread = tooLong && (listed.maxLength == nil || listed.required.isEmpty && listed.allowed.isEmpty)
            return (result.options, page.map { _ in unread || result.pageIgnored })
        }
        guard let page = rules.pageOptions(preferredLength: length) else { return (usual, true) }
        return (page.options, tooLong || page.setsIgnored)
    }

    private func copy(_ p: BrowserPayload.Copy) throws(BrowserErrorCode) -> BrowserResult.Copied {
        let value: String
        var result = BrowserResult.Copied()
        if p.field == .totp {
            let totp = try totp(.init(id: p.id, url: p.url))
            value = totp.code
            result = .init(code: totp.code, remaining: totp.remaining)
        } else {
            let c = try fillable(p.id, on: p.url)
            value = p.field == .username ? c.username.value : c.password.value
        }
        guard provider.copy(value) else { throw .copyFailed }
        onUse(p.id)
        return result
    }

    private func save(_ p: BrowserPayload.SaveLogin, for clientID: String) async throws(BrowserErrorCode) -> BrowserResult.SaveLogin {
        guard let origin = Self.webOrigin(p.url), let site = URLMatcher.site(p.url), !p.password.isEmpty else {
            throw .badRequest
        }
        guard let vault = provider.vault else { throw .locked }
        let draft = CredentialDraft(title: site.host, urls: [origin], username: p.username, password: p.password)
        let duplicates = vault.logins(changedBy: draft, on: p.url)
        let asked = OpenSave(clientID: clientID, origin: origin, username: p.username)
        // An open prompt with an older password of this login must not stay as the answer to this one.
        let isNewer = openSave?.isSameLogin(as: asked) == true
        // One in the archive is not offered on the page, nor is one of another site: saving it again changes that.
        if !isNewer, let same = duplicates.first(where: {
            $0.isLoginInUse && $0.password.value.hasSameBytes(as: p.password) && $0.belongs(to: p.url) != nil
        }) {
            // An earlier save may have failed and left this login only in memory.
            if vault.hasUnsavedChanges {
                do { try provider.vaultDidChange() } catch { throw .unsavedChanges }
            }
            return .init(result: .unchanged, id: same.id)
        }
        // A connect prompt hides this one, and closing that window would decline a save nobody saw.
        if !isNewer { try requireNoPrompt() }
        openSave = asked
        defer { if openSave?.id == asked.id { openSave = nil } }
        let decision = await confirmSave(BrowserSaveRequest(url: p.url, draft: draft, duplicates: duplicates,
                                                           offersNever: p.offersNever == true))
        // An answer whatever happened meanwhile: the browser would list the login as not saved after any error.
        if decision == .decline { return .init(result: .declined, id: nil) }
        // The browser lists this one as not saved until the newer one is answered.
        if decision == .superseded { throw .busy }
        try requireClient(clientID)
        // About the site, not the vault, which may have locked meanwhile.
        if decision == .never { return .init(result: .never, id: nil) }
        if decision == .locked { throw .locked }
        // The user may have locked the vault while the prompt was up.
        guard let vault = provider.vault else { throw .locked }
        let result: BrowserResult.SaveLogin
        switch decision {
        case .never, .decline, .locked, .superseded:
            return .init(result: .declined, id: nil)
        case .save(let edited):
            result = .init(result: .saved, id: vault.add(edited).id)
        case let .update(id, username, password):
            guard let existing = vault[id] else { throw .notFound }
            var updated = CredentialDraft(existing)
            // A form that only changes a password does not say whose it is.
            if !username.isEmpty { updated.username = username }
            updated.password = password
            updated.archived = false
            updated.remember(origin)
            do { try vault.update(id, to: updated) } catch { throw .notFound }
            result = .init(result: .updated, id: id)
        }
        do { try provider.vaultDidChange() } catch { throw .saveFailed }
        return result
    }

    private func checkSite(_ p: BrowserPayload.CheckSite) throws(BrowserErrorCode) -> BrowserResult.CheckSite {
        guard Self.webOrigin(p.url) != nil else { throw .badRequest }
        guard let vault = provider.vault else { throw .locked }
        return .init(original: vault.savedSite(lookingLike: p.url))
    }

    private func addSite(_ p: BrowserPayload.AddSite, for clientID: String) async throws(BrowserErrorCode) -> BrowserResult.AddSite {
        guard let origin = Self.webOrigin(p.url), URLMatcher.site(origin) != nil else { throw .badRequest }
        let original = try checkSite(.init(url: origin)).original
        try requireNoPrompt()
        itemPromptPending = true
        defer { itemPromptPending = false }
        let chosen = await chooseLogin(BrowserAddSiteRequest(url: origin, original: original))
        try requireClient(clientID)
        // The user may have locked the vault while the window was up.
        guard let vault = provider.vault else { throw .locked }
        guard let id = chosen else { return .init(result: .declined, login: nil) }
        guard let existing = vault[id], existing.isLoginInUse else { throw .notFound }
        var updated = CredentialDraft(existing)
        // The window says why and does not offer it; the login may have changed under it.
        guard !updated.mustNotRemember(origin) else { return .init(result: .declined, login: nil) }
        updated.remember(origin)
        if updated != CredentialDraft(existing) {
            do { try vault.update(id, to: updated) } catch { throw .notFound }
        }
        // Also when nothing was added now: an earlier try may have failed and left the site only in memory.
        if vault.hasUnsavedChanges {
            do { try provider.vaultDidChange() } catch { throw .saveFailed }
        }
        return Self.added(existing)
    }

    private static func added(_ login: Credential) -> BrowserResult.AddSite {
        .init(result: .added, login: .init(id: login.id, title: login.title.value, username: login.username.value,
                                           hasTOTP: TOTP(login.totpSecret.value) != nil, provider: login.signInProvider))
    }

    private func addProvider(_ p: BrowserPayload.AddProvider, for clientID: String) async throws(BrowserErrorCode) -> BrowserResult.AddSite {
        guard let origin = Self.webOrigin(p.url), let site = URLMatcher.site(origin) else { throw .badRequest }
        let original = try checkSite(.init(url: origin)).original
        try requireNoPrompt()
        itemPromptPending = true
        defer { itemPromptPending = false }
        let chosen = await chooseProvider(BrowserAddSiteRequest(url: origin, original: original))
        try requireClient(clientID)
        // The user may have locked the vault while the window was up.
        guard let vault = provider.vault else { throw .locked }
        guard let chosen else { return .init(result: .declined, login: nil) }
        let login = vault.add(CredentialDraft(host: site.host, origin: origin, signsInWith: chosen.name, account: chosen.account))
        do { try provider.vaultDidChange() } catch { throw .saveFailed }
        return Self.added(login)
    }

    private func cards(_ p: BrowserPayload.Cards) throws(BrowserErrorCode) -> BrowserResult.Cards {
        guard Self.secureOrigin(p.url) != nil else { throw .badRequest }
        guard let vault = provider.vault else { throw .locked }
        return .init(cards: vault.items.compactMap { item in
            guard let number = Self.cardNumber(of: item) else { return nil }
            return .init(id: item.id, title: item.displayTitle, lastDigits: number.lastDigits)
        })
    }

    private func fillCard(_ p: BrowserPayload.FillCard, for clientID: String) async throws(BrowserErrorCode) -> BrowserResult.FillCard {
        guard let origin = Self.secureOrigin(p.url) else { throw .badRequest }
        guard let vault = provider.vault else { throw .locked }
        guard let asked = vault[p.id], Self.cardNumber(of: asked) != nil else { throw .notFound }
        try requireNoPrompt()
        itemPromptPending = true
        defer { itemPromptPending = false }
        let offersCode = p.asksForCode && asked.card?.details.code.isEmpty == false
        let decision = await confirmCard(.init(url: origin, card: asked, offersCode: offersCode))
        try requireClient(clientID)
        // The user may have locked the vault, or changed the card, while the window was up.
        guard let vault = provider.vault else { throw .locked }
        guard case .fill(let includingCode) = decision else { return .init(card: nil) }
        guard let item = vault[p.id], let number = Self.cardNumber(of: item), let details = item.card?.details else { throw .notFound }
        var card = BrowserResult.FillCard.Card(number: number.digits)
        if !details.holder.isEmpty { card.holder = details.holder }
        if let expiry = CardDetails.expiry(details.expiry.filter { !$0.isWhitespace }) {
            card.month = String(expiry.prefix(2))
            let year = expiry.dropFirst(3)
            card.year = year.count == 2 ? "20\(year)" : String(year)
        }
        if offersCode, includingCode, !details.code.isEmpty { card.code = details.code }
        return .init(card: card)
    }

    /// For the browser's own question. A page causes that one, not the user, so it waits for no other window and brings
    /// none forward.
    private func signIn(_ p: BrowserPayload.SignIn, for clientID: String) async throws(BrowserErrorCode) -> BrowserResult.SignIn {
        guard let origin = Self.webOrigin(p.url) else { throw .badRequest }
        guard let vault = provider.vault else { throw .locked }
        let logins = vault.credentials(matching: p.url).filter {
            $0.signInProvider == nil && !($0.username.value.isEmpty && $0.password.value.isEmpty)
        }
        guard !logins.isEmpty else { throw .notFound }
        guard !hasPrompt else { throw .busy }
        itemPromptPending = true
        defer { itemPromptPending = false }
        let chosen = await chooseSignIn(.init(url: origin, logins: logins))
        try requireClient(clientID)
        guard provider.vault != nil else { throw .locked }
        guard let chosen, !Task.isCancelled else { return .init(login: nil) }
        // The user may have changed the login while the window was up.
        let login = try fillable(chosen, on: p.url)
        onUse(login.id)
        return .init(login: .init(username: login.username.value, password: login.password.value))
    }

    /// The number of a card in use. Nil for any other item, and for a card without a number, which has nothing to fill.
    private static func cardNumber(of item: Credential) -> CardNumber? {
        guard item.kind == .card, !item.archived.value, let details = item.card?.details, !details.number.isEmpty else { return nil }
        return CardNumber(details.number)
    }

    // MARK: Helpers

    /// The origin of an https page only: a card never goes to one that others on the network can read or change. With the
    /// host as the network knows it (`xn--…`), because other alphabets have letters that look like those of a known shop,
    /// and this address is what the user judges the page by.
    private static func secureOrigin(_ url: String) -> String? {
        guard let c = URLComponents(string: url), c.scheme?.lowercased() == "https",
              let host = c.encodedHost?.lowercased(), !host.isEmpty, host.utf8.allSatisfy({ $0 < 0x80 })
        else { return nil }
        return c.port.map { "https://\(host):\($0)" } ?? "https://\(host)"
    }

    private var hasPrompt: Bool { associationPending || itemPromptPending || openSave != nil }

    /// One window at a time. An approved browser that asks while one is open gets to see it.
    private func requireNoPrompt() throws(BrowserErrorCode) {
        guard hasPrompt else { return }
        showPrompt()
        throw .busy
    }

    /// The user may have disconnected the browser while a window was up.
    private func requireClient(_ id: String) throws(BrowserErrorCode) {
        guard clients.contains(where: { $0.id == id }) else { throw .unknownClient }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ payload: String) throws(BrowserErrorCode) -> T {
        do { return try JSONDecoder().decode(T.self, from: Data(payload.utf8)) } catch { throw .badRequest }
    }

    /// The login `id`, if it may be filled on the page at `url`.
    private func fillable(_ id: UUID, on url: String) throws(BrowserErrorCode) -> Credential {
        guard Self.webOrigin(url) != nil else { throw .badRequest }
        guard let vault = provider.vault else { throw .locked }
        guard let c = vault[id], c.isLoginInUse, c.fills(on: url) else { throw .notFound }
        return c
    }

    /// Text that stays on its own line in a prompt: no line breaks, controls or direction overrides.
    private static func isName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 100 && !name.unicodeScalars.contains(where: \.breaksAName)
    }

    /// `scheme://host[:port]` for an absolute http(s) URL, else nil.
    static func webOrigin(_ url: String) -> String? {
        guard let c = URLComponents(string: url), let scheme = c.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = c.host?.lowercased(), !host.isEmpty
        else { return nil }
        return c.port.map { "\(scheme)://\(host):\($0)" } ?? "\(scheme)://\(host)"
    }
}
