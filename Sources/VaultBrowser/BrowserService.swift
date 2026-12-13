import Foundation
import VaultCore

/// Implemented by the app. The vault never leaves the main actor.
@MainActor
public protocol BrowserVaultProvider: AnyObject {
    /// The open vault, or nil while locked.
    var vault: UnlockedVault? { get }
    /// Called after the service added or edited a credential; the app persists and syncs.
    func vaultDidChange() throws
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
}

/// What the app shows before a login submitted in the browser is written to the vault.
public struct BrowserSaveRequest: Sendable {
    /// URL of the page the login was submitted on.
    public var url: String
    /// Proposed new credential: title is the site, one URL (the page's origin), username and password.
    public var draft: CredentialDraft
    /// Existing logins this one would duplicate; offer to update one of them instead.
    public var duplicates: [Credential]
}

public enum BrowserSaveDecision: Equatable, Sendable {
    /// Add a new credential, possibly edited by the user.
    case save(CredentialDraft)
    /// Put this username and password (the submitted ones, possibly corrected by the user) and the page's site
    /// into this existing credential.
    case update(UUID, username: String, password: String)
    case decline
}

/// App-side handler for extension requests. Authenticates every request (known client, HMAC, timestamp within
/// `maxClockSkew`, unseen nonce) before touching the vault, and signs every successful response.
@MainActor
public final class BrowserService {
    public static let maxClockSkew: TimeInterval = 60
    public static let maxAssociateNonces = 256
    public static let maxNoncesPerClient = 4096

    public private(set) var clients: [BrowserClient]

    public static let passwordLengthRange = 8...128
    public static let defaultPasswordLength = 20

    private struct NonceTable {
        var entries: [String: Int64] = [:]
        var earliestTimestamp: Int64 = .max

        mutating func prune(olderThan cutoff: Int64) {
            guard !entries.isEmpty, earliestTimestamp < cutoff else { return }
            var nextEarliest = Int64.max
            entries = entries.filter { _, ts in
                guard ts >= cutoff else { return false }
                if ts < nextEarliest { nextEarliest = ts }
                return true
            }
            earliestTimestamp = nextEarliest
        }

        mutating func record(_ nonce: String, timestamp: Int64, cap: Int, cutoff: Int64) -> BrowserErrorCode? {
            prune(olderThan: cutoff)
            if entries[nonce] != nil { return .replayedNonce }
            if entries.count >= cap { return .denied }
            entries[nonce] = timestamp
            if timestamp < earliestTimestamp { earliestTimestamp = timestamp }
            return nil
        }
    }

    private let provider: any BrowserVaultProvider
    private let approveAssociation: @MainActor (BrowserAssociationRequest) async -> Bool
    private let confirmSave: @MainActor (BrowserSaveRequest) async -> BrowserSaveDecision
    private let clientsDidChange: @MainActor ([BrowserClient]) -> Void
    private let copyToClipboard: (@Sendable @MainActor (String) -> Int?)?
    private let now: () -> Date
    /// Unauthenticated `.associate` nonces, isolated from authenticated clients.
    private var seenAssociateNonces = NonceTable()
    /// Authenticated clientID -> live nonces within the freshness window.
    private var seenNonces: [String: NonceTable] = [:]
    private var associationPending = false

    /// - Parameters:
    ///   - clients: previously approved clients, as last passed to `clientsDidChange`.
    ///   - approveAssociation: asks the user whether to trust a new extension install.
    ///   - confirmSave: asks the user whether to save or update a submitted login.
    ///   - clientsDidChange: persist the list (Keychain); called after an approval or revocation.
    ///   - copyToClipboard: copies a secret to the native pasteboard and returns the auto-clear duration in seconds.
    public init(provider: any BrowserVaultProvider,
                clients: [BrowserClient] = [],
                approveAssociation: @escaping @MainActor (BrowserAssociationRequest) async -> Bool,
                confirmSave: @escaping @MainActor (BrowserSaveRequest) async -> BrowserSaveDecision,
                clientsDidChange: @escaping @MainActor ([BrowserClient]) -> Void = { _ in },
                copyToClipboard: (@Sendable @MainActor (String) -> Int?)? = nil,
                now: @escaping () -> Date = Date.init) {
        self.provider = provider; self.clients = clients
        self.approveAssociation = approveAssociation; self.confirmSave = confirmSave
        self.clientsDidChange = clientsDidChange; self.copyToClipboard = copyToClipboard; self.now = now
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
        // A response holds only optional strings, which always encode.
        return try! JSONEncoder.browser.encode(response)
    }

    public func handle(_ request: BrowserRequest) async -> BrowserResponse {
        guard request.isWellFormed else { return .failure(.badRequest) }
        let key: Data
        var association: BrowserPayload.Associate?
        if request.action == .associate {
            guard let p = try? decode(BrowserPayload.Associate.self, request.payload),
                  let k = Data(base64Encoded: p.key), k.count == 32,
                  !p.name.isEmpty, p.name.count <= 100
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
        let cutoff = nowMillis - skew
        guard request.timestamp >= cutoff, request.timestamp <= nowMillis + skew else {
            return .failure(.staleRequest)
        }
        if request.action == .associate {
            let assocKey = "\(request.clientID)\n\(request.nonce)"
            if let error = seenAssociateNonces.record(assocKey, timestamp: request.timestamp,
                                                      cap: Self.maxAssociateNonces, cutoff: cutoff) {
                return .failure(error)
            }
        } else {
            seenAssociateNonces.prune(olderThan: cutoff)
            for client in Array(seenNonces.keys) where client != request.clientID {
                seenNonces[client]?.prune(olderThan: cutoff)
                if seenNonces[client]?.entries.isEmpty == true {
                    seenNonces[client] = nil
                }
            }
            var table = seenNonces[request.clientID] ?? NonceTable()
            if let error = table.record(request.nonce, timestamp: request.timestamp,
                                        cap: Self.maxNoncesPerClient, cutoff: cutoff) {
                seenNonces[request.clientID] = table.entries.isEmpty ? nil : table
                return .failure(error)
            }
            seenNonces[request.clientID] = table
        }

        do throws(BrowserErrorCode) {
            switch request.action {
            case .associate:
                return .success(try await associate(request.clientID, association!, key: key), nonce: request.nonce, key: key)
            case .status:
                let state: BrowserResult.Status.State = provider.vault == nil ? .locked : .unlocked
                return .success(BrowserResult.Status(state: state), nonce: request.nonce, key: key)
            case .listLogins:
                return .success(try listLogins(try decode(BrowserPayload.Logins.self, request.payload)),
                                nonce: request.nonce, key: key)
            case .getLogin:
                return .success(try getLogin(try decode(BrowserPayload.GetLogin.self, request.payload)),
                                nonce: request.nonce, key: key)
            case .getLogins:
                return .success(try logins(try decode(BrowserPayload.Logins.self, request.payload)), nonce: request.nonce, key: key)
            case .getTOTP:
                return .success(try totp(try decode(BrowserPayload.TOTP.self, request.payload)), nonce: request.nonce, key: key)
            case .copySecret:
                return .success(try copySecret(try decode(BrowserPayload.CopySecret.self, request.payload)),
                                nonce: request.nonce, key: key)
            case .saveLogin:
                return .success(try await save(try decode(BrowserPayload.SaveLogin.self, request.payload)),
                                nonce: request.nonce, key: key)
            case .generatePassword:
                let p = try decode(BrowserPayload.GeneratePassword.self, request.payload)
                let length = min(max(p.length ?? Self.defaultPasswordLength, Self.passwordLengthRange.lowerBound),
                                 Self.passwordLengthRange.upperBound)
                let password: String
                do { password = try PasswordGenerator.password(PasswordOptions(length: length)) } catch { throw .badRequest }
                if p.copy == true {
                    _ = copyToClipboard?(password)
                }
                return .success(BrowserResult.GeneratedPassword(password: password), nonce: request.nonce, key: key)
            }
        } catch {
            return .failure(error)
        }
    }

    // MARK: Actions

    private func associate(_ clientID: String, _ p: BrowserPayload.Associate,
                           key: Data) async throws(BrowserErrorCode) -> BrowserResult.Associate {
        if clients.contains(where: { $0.id == clientID && $0.key == key }) { return .init(clientID: clientID) }
        guard !associationPending else { throw .denied }
        associationPending = true
        defer { associationPending = false }
        guard await approveAssociation(BrowserAssociationRequest(clientID: clientID, name: p.name)) else { throw .denied }
        clients.removeAll { $0.id == clientID }
        clients.append(BrowserClient(id: clientID, name: p.name, key: key, associatedAt: now()))
        clientsDidChange(clients)
        return .init(clientID: clientID)
    }

    private func listLogins(_ p: BrowserPayload.Logins) throws(BrowserErrorCode) -> BrowserResult.LoginSummaries {
        guard Self.webOrigin(p.url) != nil else { throw .badRequest }
        guard let vault = provider.vault else { throw .locked }
        return .init(logins: vault.credentials(matching: p.url).map {
            .init(id: $0.id, title: $0.title.value, username: $0.username.value,
                  hasTOTP: Self.validTOTP($0.totpSecret.value) != nil)
        })
    }

    private func getLogin(_ p: BrowserPayload.GetLogin) throws(BrowserErrorCode) -> BrowserResult.Login {
        guard Self.webOrigin(p.url) != nil else { throw .badRequest }
        guard let vault = provider.vault else { throw .locked }
        guard let c = vault[p.id],
              c.urls.value.contains(where: { URLMatcher.match(saved: $0, requested: p.url) != nil })
        else { throw .notFound }
        return .init(id: c.id, title: c.title.value, username: c.username.value, password: c.password.value,
                     hasTOTP: Self.validTOTP(c.totpSecret.value) != nil)
    }

    private func logins(_ p: BrowserPayload.Logins) throws(BrowserErrorCode) -> BrowserResult.Logins {
        guard Self.webOrigin(p.url) != nil else { throw .badRequest }
        guard let vault = provider.vault else { throw .locked }
        return .init(logins: vault.credentials(matching: p.url).map {
            .init(id: $0.id, title: $0.title.value, username: $0.username.value, password: $0.password.value,
                  hasTOTP: Self.validTOTP($0.totpSecret.value) != nil)
        })
    }

    private func totp(_ p: BrowserPayload.TOTP) throws(BrowserErrorCode) -> BrowserResult.TOTP {
        guard Self.webOrigin(p.url) != nil else { throw .badRequest }
        guard let vault = provider.vault else { throw .locked }
        guard let c = vault[p.id], c.urls.value.contains(where: { URLMatcher.match(saved: $0, requested: p.url) != nil }),
              let totp = Self.validTOTP(c.totpSecret.value)
        else { throw .notFound }
        let date = now()
        return .init(code: totp.code(at: date), remaining: totp.remaining(at: date))
    }

    private func copySecret(_ p: BrowserPayload.CopySecret) throws(BrowserErrorCode) -> BrowserResult.Copied {
        guard Self.webOrigin(p.url) != nil else { throw .badRequest }
        guard let vault = provider.vault else { throw .locked }
        guard let c = vault[p.id],
              c.urls.value.contains(where: { URLMatcher.match(saved: $0, requested: p.url) != nil })
        else { throw .notFound }
        let secret: String
        switch p.field {
        case .username:
            secret = c.username.value
        case .password:
            secret = c.password.value
        case .totp:
            guard let totp = Self.validTOTP(c.totpSecret.value) else { throw .notFound }
            secret = totp.code(at: now())
        }
        guard let copyToClipboard else {
            return .init(copied: false, clearAfterSeconds: nil)
        }
        return .init(copied: true, clearAfterSeconds: copyToClipboard(secret))
    }

    private func save(_ p: BrowserPayload.SaveLogin) async throws(BrowserErrorCode) -> BrowserResult.SaveLogin {
        guard let origin = Self.webOrigin(p.url), let site = URLMatcher.site(p.url), !p.password.isEmpty else {
            throw .badRequest
        }
        guard let vault = provider.vault else { throw .locked }
        let draft = CredentialDraft(title: site.host, urls: [origin], username: p.username, password: p.password)
        let duplicates = vault.duplicates(of: draft)
        if let same = duplicates.first(where: { $0.password.value == p.password }) {
            return .init(result: .unchanged, id: same.id)
        }
        let decision = await confirmSave(BrowserSaveRequest(url: p.url, draft: draft, duplicates: duplicates))
        // The user may have locked the vault while the prompt was up.
        guard let vault = provider.vault else { throw .locked }
        let result: BrowserResult.SaveLogin
        switch decision {
        case .decline:
            return .init(result: .declined, id: nil)
        case .save(let edited):
            result = .init(result: .saved, id: vault.add(edited).id)
        case let .update(id, username, password):
            guard let existing = vault[id] else { throw .notFound }
            var updated = CredentialDraft(existing)
            updated.username = username
            updated.password = password
            let matches = updated.urls.contains { URLMatcher.match(saved: $0, requested: p.url) != nil }
            // A login with an https address never gains an http one: it would start filling on pages the
            // network can read and rewrite.
            let downgrades = !site.isSecure && updated.urls.contains { URLMatcher.site($0)?.isSecure == true }
            if !matches && !downgrades { updated.urls.append(origin) }
            do { try vault.update(id, to: updated) } catch { throw .notFound }
            result = .init(result: .updated, id: id)
        }
        do { try provider.vaultDidChange() } catch { throw .saveFailed }
        return result
    }

    // MARK: Helpers

    private static func validTOTP(_ secret: String) -> TOTP? {
        guard let totp = TOTP(secret), !totp.secret.isEmpty else { return nil }
        return totp
    }

    private func decode<T: Decodable>(_ type: T.Type, _ payload: String) throws(BrowserErrorCode) -> T {
        do { return try JSONDecoder().decode(T.self, from: Data(payload.utf8)) } catch { throw .badRequest }
    }

    /// `scheme://host[:port]` for an absolute http(s) URL, else nil.
    static func webOrigin(_ url: String) -> String? {
        guard let c = URLComponents(string: url), let scheme = c.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = c.host?.lowercased(), !host.isEmpty
        else { return nil }
        return c.port.map { "\(scheme)://\(host):\($0)" } ?? "\(scheme)://\(host)"
    }
}
