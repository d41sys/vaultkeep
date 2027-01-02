import Foundation

/// The names of the fields a kind of thing needs, such as a passport, and which of them are secret. It has no place for
/// a value.
public struct FieldTemplate: Codable, Equatable, Identifiable, Sendable, UserNamed {
    public struct Field: Codable, Equatable, Sendable {
        public let name: String
        public let isSecret: Bool

        public init(_ name: String, isSecret: Bool = false) {
            self.name = name; self.isSecret = isSecret
        }
    }

    public let id: String
    public var name: String
    /// What a new item with these fields is.
    public let kind: ItemKind
    public let fields: [Field]

    init(id: String, name: String, kind: ItemKind, fields: [Field]) {
        self.id = id; self.name = name; self.kind = kind; self.fields = fields
    }

    /// One of the user's own, from the fields of an item. Nil without a name for it or for any of the fields.
    public init?(name: String, keeping fields: [CustomField], kind: ItemKind) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var seen = Set<FieldName>()
        let fields = fields.compactMap { field -> Field? in
            guard let name = FieldName(field.name), seen.insert(name).inserted else { return nil }
            return Field(field.name.trimmingCharacters(in: .whitespacesAndNewlines), isSecret: field.isSecret)
        }
        guard !name.isEmpty, !fields.isEmpty else { return nil }
        self.init(id: UUID().uuidString, name: name, kind: kind, fields: fields)
    }
}

/// What the user gives a name of its own, such as a template or a kept search.
public protocol UserNamed {
    var name: String { get }
}

/// How the names of two fields, templates or kept searches are compared: without regard to case and the space around them.
private struct FieldName: Hashable {
    private let text: String

    /// Nil for a blank one.
    init?(_ name: String) {
        text = name.trimmingCharacters(in: .whitespacesAndNewlines).folding(options: .caseInsensitive, locale: nil)
        if text.isEmpty { return nil }
    }
}

extension FieldTemplate {
    /// Secret is what grants access and, as on a card, the number that stands for the person or the account.
    public static let builtIn = [bankAccount, passport, drivingLicence, identityCard, softwareLicence, membership, server, database]

    public static let bankAccount = FieldTemplate(id: "bank-account", name: "Bank account", kind: .note, fields: [
        .init("Bank"), .init("Account holder"), .init("Account number", isSecret: true), .init("IBAN", isSecret: true),
        .init("BIC or SWIFT"), .init("Sort or routing code"), .init("PIN", isSecret: true),
    ])

    public static let passport = FieldTemplate(id: "passport", name: "Passport", kind: .note, fields: [
        .init("Full name"), .init("Passport number", isSecret: true), .init("Nationality"), .init("Date of birth"),
        .init("Place of birth"), .init("Issued by"), .init("Issue date"), .init("Expiry date"),
    ])

    public static let drivingLicence = FieldTemplate(id: "driving-licence", name: "Driving licence", kind: .note, fields: [
        .init("Full name"), .init("Licence number", isSecret: true), .init("Date of birth"), .init("Vehicle categories"),
        .init("Issued by"), .init("Issue date"), .init("Expiry date"),
    ])

    public static let identityCard = FieldTemplate(id: "identity-card", name: "Identity card", kind: .note, fields: [
        .init("Full name"), .init("Identity number", isSecret: true), .init("Nationality"), .init("Date of birth"),
        .init("Issued by"), .init("Issue date"), .init("Expiry date"),
    ])

    public static let softwareLicence = FieldTemplate(id: "software-licence", name: "Software licence", kind: .note, fields: [
        .init("Licence key", isSecret: true), .init("Version"), .init("Licensed to"), .init("Email"), .init("Order number"),
        .init("Purchase date"), .init("Expiry date"),
    ])

    public static let membership = FieldTemplate(id: "membership", name: "Membership", kind: .note, fields: [
        .init("Organisation"), .init("Member name"), .init("Member number"), .init("PIN", isSecret: true), .init("Phone"),
        .init("Member since"), .init("Expiry date"),
    ])

    public static let server = FieldTemplate(id: "server", name: "Server", kind: .login, fields: [
        .init("Host"), .init("Port"), .init("Username"), .init("Password", isSecret: true),
        .init("Administrator password", isSecret: true), .init("Hosting provider"),
    ])

    public static let database = FieldTemplate(id: "database", name: "Database", kind: .login, fields: [
        .init("Database type"), .init("Host"), .init("Port"), .init("Database name"), .init("Username"),
        .init("Password", isSecret: true), .init("Connection string", isSecret: true),
    ])
}

extension Array where Element: UserNamed {
    /// The one with this name, whatever its case.
    public func named(_ name: String) -> Element? {
        FieldName(name).flatMap { name in first { FieldName($0.name) == name } }
    }

    /// Whether each has a name that no other has.
    public var haveOwnNames: Bool {
        var seen = Set<FieldName>()
        return allSatisfy { element in FieldName(element.name).map { seen.insert($0).inserted } ?? false }
    }
}

extension [FieldTemplate] {
    /// Adds `template`, in place of one with the same name.
    public mutating func keep(_ template: FieldTemplate) {
        if let old = named(template.name), let index = firstIndex(of: old) { self[index] = template } else { append(template) }
    }
}

extension CredentialDraft {
    /// A new item that starts with the name and the fields of `template`.
    public init(_ template: FieldTemplate) {
        self.init(title: template.name, kind: template.kind)
        addFields(of: template)
    }

    /// Adds the fields of `template` that are not there yet, empty, and returns how many. A login has a place of its own
    /// for the username and the password.
    @discardableResult
    public mutating func addFields(of template: FieldTemplate) -> Int {
        var taken = Set(customFields.compactMap { FieldName($0.name) })
        if kind == .login { taken.formUnion(["Username", "Password"].compactMap(FieldName.init)) }
        let new = template.fields.filter { field in FieldName(field.name).map { taken.insert($0).inserted } ?? false }
        customFields += new.map { CustomField(name: $0.name, value: "", isSecret: $0.isSecret) }
        return new.count
    }

    /// Without the fields that have no value, except those that were `saved` without one.
    public func withoutEmptyFields(saved: [CustomField]) -> CredentialDraft {
        let kept = Set(saved.filter(\.value.isEmpty).map(\.name))
        var draft = self
        draft.customFields.removeAll { $0.value.isEmpty && !kept.contains($0.name) }
        return draft
    }
}
