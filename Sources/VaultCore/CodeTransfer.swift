import Foundation

/// What one "transfer accounts" QR code of Google Authenticator holds: the keys of several accounts. Many accounts are
/// spread over several such codes.
public struct CodeTransfer: Equatable, Sendable {
    public enum Problem: Error, Equatable, Sendable {
        case notATransfer
        /// Cut off, or with something in it that no such code has.
        case damaged
    }

    public struct Account: Equatable, Sendable {
        public let issuer: String?
        public let name: String?
        /// What goes into a login, or why VaultKeep cannot make these codes.
        public let code: Result<CodeSetup, CodeSetup.Refusal>
    }

    public let accounts: [Account]
    /// Codes that were made together have the same number, and each its place among them.
    let batch: UInt64
    let index: Int
    let count: Int

    /// A QR code holds fewer than 3000 bytes, and the app that makes these puts ten accounts into one.
    private static let maxLength = 16 * 1024, maxCount = 1000

    public init(_ text: String) throws(Problem) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.prefix(20).lowercased() == "otpauth-migration://" else { throw .notATransfer }
        guard text.utf8.count <= Self.maxLength,
              // Not `URLComponents.queryItems`: a plus that was not encoded belongs to the data.
              let query = URLComponents(string: text)?.percentEncodedQuery,
              let data = query.split(separator: "&").first(where: { $0.hasPrefix("data=") })?.dropFirst(5).removingPercentEncoding,
              let bytes = Data(base64Encoded: data.padding(toLength: (data.count + 3) / 4 * 4, withPad: "=", startingAt: 0))
        else { throw .damaged }

        var accounts: [Account] = [], batch: UInt64 = 0, index: UInt64 = 0, count: UInt64 = 1
        for field in try Self.fields(of: bytes) {
            switch (field.number, field.value) {
            case (1, .bytes(let account)): accounts.append(try Self.account(account))
            case (3, .number(let value)): count = value
            case (4, .number(let value)): index = value
            case (5, .number(let value)): batch = value
            case (1, _), (3, _), (4, _), (5, _): throw .damaged
            default: break
            }
        }
        guard !accounts.isEmpty, (1...UInt64(Self.maxCount)).contains(count), index < count else { throw .damaged }
        (self.accounts, self.batch, self.index, self.count) = (accounts, batch, Int(index), Int(count))
    }

    private static func account(_ bytes: Data) throws(Problem) -> Account {
        var key = Data(), name = "", issuer = "", algorithm: UInt64 = 0, digits: UInt64 = 0, type: UInt64 = 0
        for field in try fields(of: bytes) {
            switch (field.number, field.value) {
            case (1, .bytes(let value)): key = value
            case (2, .bytes(let value)): name = String(decoding: value, as: UTF8.self)
            case (3, .bytes(let value)): issuer = String(decoding: value, as: UTF8.self)
            case (4, .number(let value)): algorithm = value
            case (5, .number(let value)): digits = value
            case (6, .number(let value)): type = value
            case (1, _), (2, _), (3, _), (4, _), (5, _), (6, _): throw .damaged
            default: break
            }
        }
        // The names as a set-up link writes them, so that they are read by the same rules.
        var link = URLComponents()
        (link.scheme, link.host) = ("otpauth", "totp")
        link.path = "/" + (issuer.isEmpty || name.hasPrefix("\(issuer):") ? name : "\(issuer):\(name)")
        link.queryItems = [.init(name: "secret", value: Base32.encode(key))]
        if !issuer.isEmpty { link.queryItems?.append(.init(name: "issuer", value: issuer)) }
        // Nothing said means what nearly every website uses.
        let algorithms: [UInt64: String] = [0: "SHA1", 1: "SHA1", 2: "SHA256", 3: "SHA512"], lengths: [UInt64: String] = [0: "6", 1: "6", 2: "8"]
        if let name = algorithms[algorithm], name != "SHA1" { link.queryItems?.append(.init(name: "algorithm", value: name)) }
        if let length = lengths[digits], length != "6" { link.queryItems?.append(.init(name: "digits", value: length)) }

        let text = link.string ?? "", names = CodeSetup.names(ofLink: text)
        let code = Result { () throws(CodeSetup.Refusal) in
            if type == 1 { throw .counterBased }
            guard type == 2, algorithms[algorithm] != nil, lengths[digits] != nil else { throw .unsupported }
            return try CodeSetup(text)
        }
        return Account(issuer: names.issuer, name: names.account, code: code)
    }

    // MARK: Protocol Buffers

    private enum Value {
        case number(UInt64)
        case bytes(Data)
        /// Of a fixed length, which none of the fields read here has.
        case other
    }

    private static func fields(of message: Data) throws(Problem) -> [(number: UInt64, value: Value)] {
        var rest = message[...], fields: [(UInt64, Value)] = []
        func number() throws(Problem) -> UInt64 {
            var value: UInt64 = 0
            for shift in stride(from: UInt64(0), to: 64, by: 7) {
                guard let byte = rest.popFirst() else { throw .damaged }
                value |= UInt64(byte & 0x7F) << shift
                if byte < 0x80 { return value }
            }
            throw .damaged
        }
        func bytes(_ count: UInt64) throws(Problem) -> Data {
            guard count <= UInt64(rest.count) else { throw .damaged }
            defer { rest = rest.dropFirst(Int(count)) }
            return Data(rest.prefix(Int(count)))
        }
        while !rest.isEmpty {
            let tag = try number()
            let value: Value
            switch tag & 7 {
            case 0: value = .number(try number())
            case 2: value = .bytes(try bytes(try number()))
            case 1, 5:
                _ = try bytes(tag & 7 == 1 ? 8 : 4)
                value = .other
            default: throw .damaged
            }
            fields.append((tag >> 3, value))
        }
        return fields
    }
}

/// The transfer codes read so far, in whatever order they came.
public struct CodeTransferSet: Equatable, Sendable {
    /// Each account once. The place of one never changes.
    public private(set) var accounts: [CodeTransfer.Account] = []
    private var parts: [CodeTransfer] = []

    public init() {}

    /// How many codes were read, and how many there are in all.
    public var read: Int { parts.count }
    public var total: Int { Dictionary(parts.map { ($0.batch, $0.count) }, uniquingKeysWith: max).values.reduce(0, +) }

    /// False if this code was read before.
    @discardableResult
    public mutating func add(_ part: CodeTransfer) -> Bool {
        guard !parts.contains(where: { $0.batch == part.batch && $0.index == part.index && $0.count == part.count }) else { return false }
        parts.append(part)
        for account in part.accounts where !accounts.contains(where: { $0.isSame(as: account) }) { accounts.append(account) }
        return true
    }
}

extension CodeTransfer.Account {
    fileprivate func isSame(as other: Self) -> Bool {
        if case .success(let code) = code, case .success(let other) = other.code { return code.isSameCode(as: other.link) }
        return self == other
    }

    /// Plain text of a limited length, as of any code that comes from outside.
    public var shownIssuer: String? { CodeSetup.shown(issuer) }
    public var shownName: String? { CodeSetup.shown(name) }
}

extension CodeSetup {
    /// Whether `saved`, the code of a login, gives the same codes.
    public func isSameCode(as saved: String) -> Bool { link.isSameCode(as: saved) }

    /// Which login of `logins` gets this code if the user says nothing else: one of its service and with its account, or the only
    /// one of its service. None if it is not clear.
    public func bestLogin(in logins: [Credential]) -> Credential? {
        let ofService = logins.filter(isNamedAfterService), withAccount = ofService.filter(hasAccount)
        if !withAccount.isEmpty { return withAccount.count == 1 ? withAccount[0] : nil }
        // The only login of the service, unless it clearly is of another account.
        guard ofService.count == 1, savedAccount == nil || ofService[0].username.value.isEmpty else { return nil }
        return ofService[0]
    }
}
