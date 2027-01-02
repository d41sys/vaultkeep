import Foundation

/// Why a file is refused as a whole.
public enum ImportError: Error, Equatable, Sendable {
    case tooLarge
    case tooManyRows
    /// Not UTF-8 text.
    case notText
    /// A quote that is never closed, or text after a closing quote.
    case badQuotes(row: Int)
    case empty
    /// Column names and nothing else.
    case noLogins
    /// The column names are not those of a known source, so they have to be assigned by hand.
    case unknownColumns
    /// The first row does not name the columns of a comma-separated file.
    case noHeader
}

/// An attached file of an item, which is not imported.
public struct ImportAttachment: Sendable, Equatable {
    /// The number of the item.
    public let number: Int
    public let file: String
}

/// Something a file holds that the vault does not get.
public struct Omission: Sendable, Equatable {
    public enum What: Sendable, Hashable {
        /// An http address, kept from a login that has an https one.
        case address(String)
        /// So many old passwords that the history has no place for.
        case oldPasswords(Int)
        /// So many custom fields that are over what a login gets from files.
        case fields(Int)
        /// The title of the row, where the login keeps another.
        case title(String)
        /// The whole row, which the user left out, or which only repeats one the user left out.
        case skipped
        case unreadable
        /// A row whose kind of item is not known, or is not the one its values are of.
        case wrongKind
        /// Nothing in it that can be imported.
        case empty
        case attachment(String)
        /// A passkey. Nothing of it is told.
        case passkey
        /// A reference to another entry, in the field of this name, that does not lead to one value.
        case reference(String)
        /// An old password that was a reference to another entry, which is not kept.
        case oldReference
        /// A field of this name had another value before the one that is imported.
        case repeated(String)
        /// A value with a sign written as in HTML, such as "&amp;", which the program may have made of another.
        case htmlEscape
        /// A date the item expires on, which cannot be read.
        case expiry
        /// Something a program does with the item, by what the program calls it.
        case setting(String)
        case trashed
        /// A key of the item that the format does not describe. Only its name is told, never what it holds.
        case unknown(String)
        /// What a file holds beside its items, by the place: an unknown key, or with none a vault's description.
        case outsideItems(String, key: String?)
        /// A folder of the file in which no item is, or one in the trash.
        case folder(String, trashed: Bool)
        /// Something in a picked folder beside what is read.
        case besideData(String)
        /// A column of the file that the user left out.
        case column(String)

        /// Whether the value is in the vault all the same, and only has to be looked at.
        public var isImported: Bool { self == .htmlEscape }

        /// The place of this kind in a list of omissions: what only the file may still hold comes first.
        public var rank: Int {
            switch self {
            case .passkey: 0
            case .reference, .oldReference, .repeated, .htmlEscape, .expiry: 1
            case .address: 2
            case .oldPasswords: 3
            case .fields: 4
            case .title: 5
            case .skipped: 6
            case .unreadable, .wrongKind: 7
            case .empty: 8
            case .attachment: 9
            case .unknown, .setting, .outsideItems, .folder, .besideData: 10
            case .trashed: 11
            case .column: 12
            }
        }
    }

    /// The number of the row or item; nil for a column.
    public let number: Int?
    public let what: What

    public init(_ number: Int?, _ what: What) { (self.number, self.what) = (number, what) }
}

/// The logins of a file, read but not yet compared with a vault. Every reader makes one.
public struct LoginImport: Sendable {
    public static let rowLimit = 20_000

    /// The program the file is from; nil if the columns were assigned by hand.
    public let sourceName: String?
    /// VaultKeep's own file, which holds logins as they were saved.
    let isOwnFile: Bool
    let rows: [ImportPreview.Addition]
    /// The numbers of the rows or items that could not be read.
    let unreadable: [Int]
    /// The numbers of the rows whose only values are in columns that are left out, or that have no values at all.
    let empty: [Int]
    /// The columns whose values are kept in secret custom fields, and those that are not imported.
    var keptColumns: [String]
    let leftOut: [String]
    /// The numbers of the rows with a one-time-code value that is kept in a secret custom field, not as the code.
    let unusableCodes: [Int]
    /// What each item is called, by its number. Empty where rows are told apart by their numbers.
    var names: [Int: String] = [:]
    /// The secure notes and cards as version 0.1 saved them from the same file, as logins, by number. The vault can still
    /// have them so.
    var asLogins: [Int: ImportPreview.Addition] = [:]
    /// Those of `unreadable` that are so because of the kind of item they say they are.
    var wrongKind: Set<Int> = []
    /// The numbers of the items in the trash, which are left out.
    var trashed: [Int] = []
    var attachments: [ImportAttachment] = []
    /// What the items hold that the reader does not know, by name.
    var unknown: [Omission] = []
    var itemSource: ItemSource?
    var onePif: OnePifPick?
    /// The picked folder holds files besides the one that is read.
    var leavesFiles = false

    public var rowCount: Int { rows.count + unreadable.count + empty.count }
}

/// What importing a file into a vault would do.
public struct ImportPreview: Sendable {
    public struct Addition: Sendable {
        public let number: Int
        public let draft: CredentialDraft
        /// The passwords the login had before, newest first.
        public var history: [PasswordHistoryEntry] = []
        /// How many old passwords of the file are over what a history keeps.
        var droppedOldPasswords = 0
        /// The file gives no title: the reader made one, which is nothing to miss.
        var madeUpTitle = false
        /// The field of the draft that holds several fields of the item, and how many.
        var joinedFields: (field: CustomField, count: Int)?

        /// The title the file gives the row, if it gives one.
        var title: String? { madeUpTitle || draft.title.isEmpty ? nil : draft.title }

        /// The draft as saved logins are compared with it: a title the file does not give tells nothing apart.
        var compared: CredentialDraft {
            var draft = draft
            if madeUpTitle { draft.title = "" }
            return draft
        }
    }

    /// A row that the duplicate check matches with a saved login, which it is not the same as. The rows that complete one
    /// login are one match, with the number of the first and the values of all.
    public struct Match: Identifiable, Sendable {
        /// The values of a login once rows are in it, and the old passwords they add.
        fileprivate struct Outcome: Sendable {
            let draft: CredentialDraft, oldPasswords: [PasswordHistoryEntry]
            /// What the login then lacks of each row, but for titles that a saved login has otherwise.
            let leftOut: [Omission]
        }

        public let number: Int
        public let draft: CredentialDraft
        /// The login an update would change.
        public let existing: Credential
        /// How many rows of the file it is.
        public let rowCount: Int
        /// The numbers of those rows, and of the ones that only repeat them.
        fileprivate let numbers: [Int]
        /// The titles of these rows that the saved login does not have.
        fileprivate let otherTitles: [Int: String]
        /// The saved login after an update, or as it is if nothing can be taken; and a new login made instead.
        fileprivate let updated: Outcome, new: Outcome
        /// The fields in which the row has what the login does not, and whether it has older passwords besides.
        public let differences: [ImportField]
        public var addsOldPasswords: Bool { !updated.oldPasswords.isEmpty }
        /// The http addresses that completing or updating does not add.
        public var barred: [String] {
            updated.leftOut.compactMap { if case .address(let url) = $0.what { url } else { nil } }
        }
        /// How many old passwords the history then has no place for.
        public let oldPasswordsLeftOut: Int
        /// Whether some custom fields are over what a login gets.
        public var leavesFieldsOut: Bool {
            updated.leftOut.contains { if case .fields = $0.what { true } else { false } }
        }
        /// The row's title, if completing or updating leaves the login another.
        public var lostTitle: String? { existing.title.value.isEmpty ? nil : otherTitles[number] }
        /// All that the row has and the login lacks is what the login cannot take, so nothing is done unless the user
        /// asks for a new login.
        public let isBlocked: Bool
        /// False if updating would leave the login as it is.
        public let updateChanges: Bool
        /// The row only adds to the login: nothing that both have differs.
        public let completes: Bool
        /// False if updating would change nothing, would take from the login what another row of the file has, if a
        /// row before this one already updates it, or if it would not give the login the row's title. The row can then
        /// only be added or skipped.
        public let canUpdate: Bool
        public var id: Int { number }
        /// The host of the row's first website, or nothing.
        public var host: String { draft.urls.lazy.compactMap { URLMatcher.site($0)?.host }.first ?? "" }
        /// The values of the login that an update moves to secret custom fields.
        public var replaced: [ImportField] {
            var fields: [ImportField] = []
            let username = existing.username.value
            if !username.isEmpty, !draft.username.isEmpty, !draft.username.hasSameBytes(as: username) {
                fields.append(.username)
            }
            if draft.isOtherCode(than: existing.totpSecret.value) { fields.append(.totp) }
            if !existing.notes.value.isEmpty, !existing.notes.value.holdsNotes(draft.notes) { fields.append(.notes) }
            if draft.kind == .card, let card = existing.card?.details {
                fields += ImportField.ofCard.filter { field in
                    field.ofCard.map { !card[keyPath: $0].isEmpty } == true && !card.holds(field, of: draft.card)
                }
            }
            return fields
        }

        public var choices: [ConflictChoice] { ConflictChoice.allCases.filter { canUpdate || $0 != .update } }
        public var defaultChoice: ConflictChoice { completes ? .update : isBlocked ? .skip : .add }

        /// What is done for `choice`: a row that cannot update is treated as if nothing was chosen.
        public func allowed(_ choice: ConflictChoice) -> ConflictChoice {
            choices.contains(choice) ? choice : defaultChoice
        }
    }

    /// The program the file is from; nil if the columns were assigned by hand.
    public let sourceName: String?
    /// The password manager whose items these are; nil for a file with columns.
    public let itemSource: ItemSource?
    public var isFromOnePassword: Bool { itemSource == .onePassword }
    /// How the file of 1Password 7 was picked; nil if it is another file.
    public let onePif: OnePifPick?
    /// The picked folder of 1Password 7 holds files besides its data file.
    public let leavesFiles: Bool
    /// The columns whose values go into secret custom fields, and those that are not imported.
    public let keptColumns: [String], leftOut: [String]
    /// The numbers of the rows with a one-time-code value that goes into a secret custom field.
    public let unusableCodes: [Int]
    /// The numbers of the rows that have nothing to import.
    public let empty: [Int]
    public fileprivate(set) var added: [Addition] = []
    /// How many of `added` are of each kind.
    public fileprivate(set) var addedKinds: [ItemKind: Int] = [:]
    /// The rows that add to a saved login.
    public fileprivate(set) var completions: [Match] = []
    public fileprivate(set) var conflicts: [Match] = []
    /// The numbers of the rows that are skipped because nothing would be lost.
    public fileprivate(set) var alreadySaved: [Int] = []
    /// Of those, the ones that only repeat a row that matches a login, by that row's number.
    public fileprivate(set) var repeats: [Int: [Int]] = [:]
    /// The titles of rows that the vault's login has under another.
    fileprivate var lostTitles: [Int: LostTitle] = [:]
    public let unreadable: [Int]
    /// What each item is called, by its number. Empty where rows are told apart by their numbers.
    public let names: [Int: String]
    /// The username of each row that has one.
    public let usernames: [Int: String]
    public let trashed: Int
    public let attachments: [ImportAttachment]
    /// How many attached files are not imported, with those that belong to no item.
    public var attachedFiles: Int { alwaysOmitted.attachedFiles }
    /// What the vault does not get whatever the user chooses.
    fileprivate var alwaysOmitted: [Omission]
    /// The items whose name and username another item of the file has too, and the matches that read like another: a
    /// list tells those apart by their numbers. Both are empty where rows have no names. Found once, not while drawing.
    public private(set) var alikeItems: Set<Int> = []
    public private(set) var alikeMatches: Set<Int> = []

    fileprivate struct LostTitle: Equatable, Sendable {
        let title: String, login: UUID
    }

    /// All that the file holds and the vault does not get, if the rows that match saved logins are treated as
    /// `choices` says: the one account of it, for the preview and for the report.
    public func notImported(choices: [Int: ConflictChoice]) -> [Omission] {
        var list = alwaysOmitted
        // The titles that matches give to logins that have none.
        var given: [UUID: String] = [:]
        var titles = lostTitles
        for match in completions + conflicts {
            let choice = match.allowed(choices[match.number] ?? match.defaultChoice)
            switch choice {
            case .add: list += match.new.leftOut
            case .skip where !match.isBlocked: list += match.numbers.map { .init($0, .skipped) }
            // The login has everything else of a blocked row, so only what it cannot take is missing.
            case .skip, .update:
                list += match.updated.leftOut
                for (number, title) in match.otherTitles { titles[number] = .init(title: title, login: match.existing.id) }
                if choice == .update, match.existing.title.value.isEmpty { given[match.existing.id] = match.updated.draft.title }
            }
        }
        for (number, lost) in titles where given[lost.login] != lost.title {
            list.append(.init(number, .title(lost.title)))
        }
        return list.sorted { ($0.what.rank, $0.number ?? 0) < ($1.what.rank, $1.number ?? 0) }
    }

    fileprivate mutating func findAlike() {
        guard !names.isEmpty else { return }
        func shared(_ readings: [(number: Int, reading: [String])]) -> Set<Int> {
            var counts: [[String]: Int] = [:]
            for entry in readings { counts[entry.reading, default: 0] += 1 }
            return Set(readings.filter { counts[$0.reading, default: 0] > 1 }.map(\.number))
        }
        alikeItems = shared(names.map { ($0.key, [$0.value, usernames[$0.key] ?? ""]) })
        alikeMatches = shared((completions + conflicts).map {
            ($0.number, [$0.existing.displayTitle, $0.draft.username, $0.host, names[$0.number] ?? ""])
        })
    }

    /// How many logins importing with `choices` adds or changes.
    public func importCount(choices: [Int: ConflictChoice]) -> Int {
        added.count + (completions + conflicts).count { $0.allowed(choices[$0.number] ?? $0.defaultChoice) != .skip }
    }

    /// A match without a choice gets its `defaultChoice`.
    public func batch(choices: [Int: ConflictChoice]) -> LoginBatch {
        var batch = LoginBatch()
        batch.added = added.map { .init(draft: $0.draft, oldPasswords: $0.history) }
        for match in completions + conflicts {
            switch match.allowed(choices[match.number] ?? match.defaultChoice) {
            case .add: batch.added.append(.init(draft: match.new.draft, oldPasswords: match.new.oldPasswords))
            case .update:
                batch.updated.append(.init(id: match.existing.id, draft: match.updated.draft,
                                           oldPasswords: match.updated.oldPasswords))
            case .skip: break
            }
        }
        return batch
    }

    /// Whether every row would be treated as in `other`.
    public func saysTheSame(as other: ImportPreview) -> Bool {
        func same(_ a: Match, _ b: Match) -> Bool {
            a.number == b.number && a.existing.id == b.existing.id && a.canUpdate == b.canUpdate
                && a.differences == b.differences && a.addsOldPasswords == b.addsOldPasswords && a.replaced == b.replaced
                && a.oldPasswordsLeftOut == b.oldPasswordsLeftOut && a.isBlocked == b.isBlocked
                && a.numbers == b.numbers && a.otherTitles == b.otherTitles
                && a.updated.leftOut == b.updated.leftOut && a.new.leftOut == b.new.leftOut
                && a.existing.title.value == b.existing.title.value
        }
        return added.map(\.number) == other.added.map(\.number) && alreadySaved == other.alreadySaved
            && alwaysOmitted == other.alwaysOmitted
            && lostTitles == other.lostTitles && repeats == other.repeats
            && completions.elementsEqual(other.completions, by: same) && conflicts.elementsEqual(other.conflicts, by: same)
    }
}

extension [Omission] {
    /// How many of them are attached files.
    public var attachedFiles: Int { count { if case .attachment = $0.what { true } else { false } } }
}

public enum ConflictChoice: CaseIterable, Sendable {
    case add, update, skip
}

extension LoginImport {
    /// Compares with `logins`, the vault's. Takes them rather than the vault, so that it can run off the main actor.
    public func preview(against logins: [Credential]) -> ImportPreview { preview(against: logins, check: {}) }

    /// The same, ended by a `CancellationError` soon after `cancellation` is raised.
    public func preview(against logins: [Credential], _ cancellation: CancellationFlag) throws -> ImportPreview {
        try preview(against: logins, check: cancellation.check)
    }

    func preview(against logins: [Credential], check: () throws -> Void) rethrows -> ImportPreview {
        var preview = ImportPreview(sourceName: sourceName, itemSource: itemSource,
                                    onePif: onePif, leavesFiles: leavesFiles, keptColumns: keptColumns, leftOut: leftOut, unusableCodes: unusableCodes,
                                    empty: empty, unreadable: unreadable, names: names,
                                    usernames: Dictionary(rows.compactMap {
                                        $0.draft.username.isEmpty ? nil : ($0.number, $0.draft.username)
                                    }, uniquingKeysWith: { first, _ in first }),
                                    trashed: trashed.count + unknown.count {
                                        if case .folder(_, trashed: true) = $0.what { true } else { false }
                                    },
                                    attachments: attachments, alwaysOmitted: [])
        var omitted = leftOut.map { Omission(nil, .column($0)) }
        omitted += unreadable.map { .init($0, wrongKind.contains($0) ? .wrongKind : .unreadable) } + empty.map { .init($0, .empty) }
        omitted += trashed.map { .init($0, .trashed) } + attachments.map { .init($0.number, .attachment($0.file)) }
        omitted += unknown
        omitted += rows.compactMap {
            $0.droppedOldPasswords > 0 ? .init($0.number, .oldPasswords($0.droppedOldPasswords)) : nil
        }
        var saved = HeldValues<UUID>(titleCounts: false), read = HeldValues<Int>(titleCounts: true), candidates = DuplicateIndex()
        // In a set order, so that of several logins that have a row the same one is taken every time.
        for login in logins.sorted(by: { $0.precedes($1) }) {
            try saved.insert(FilledLogin(login), as: login.id, check: check)
            if !login.archived.value { candidates.insert(login) }
        }
        for login in logins.filter(\.archived.value).sorted(by: { $0.precedes($1) }) {
            try check()
            candidates.insert(login)
        }
        // The logins that rows of the file have as they are saved now.
        var kept: Set<UUID> = []
        var groups: [MatchedRows] = []
        // The rows that match a login version 0.1 made of a secure note or card, as they would be added.
        var asItems: [Int: ImportPreview.Addition] = [:]
        // The group of each matched row, and of each login that rows only add to.
        var matched: [Int: Int] = [:], joinable: [UUID: Int] = [:]
        // The saved login that has each row that one holds, itself or through the row it repeats.
        var holding: [Int: (id: UUID, title: String)] = [:]
        // A password that a row of the file has is not outdated.
        let inFile = Set(rows.map(\.draft.password))
        // Looked up before any row is matched: a login the file has as it is stands for that item, also for the rows
        // before it, and no other item changes what it has.
        let holders = try rows.map { row in
            let holder = try saved.holder(of: row, check: check)
            guard holder == nil || holder?.title != row.title,
                  let old = try asLogins[row.number].flatMap({ try saved.holder(of: $0, check: check) })
            else { return holder }
            return old.title == row.title ? old : holder ?? old
        }
        for holder in holders { if let holder { kept.insert(holder.id) } }
        for (row, holder) in zip(rows, holders) {
            try check()
            // Before this one, which no row holds yet. Two logins of VaultKeep's file that look alike were two logins of
            // the vault it came from.
            let earlier = isOwnFile || holder != nil ? nil : try read.holder(of: row, check: check)
            // Also a row that a login has: a later one can say the same, on this import as on the next.
            if !isOwnFile, earlier == nil {
                try read.insert(FilledLogin(row.draft, history: row.history), as: row.number, check: check)
            }
            // A login that has everything goes before the rows read so far.
            if holder != nil || earlier != nil {
                preview.alreadySaved.append(row.number)
                if let holder {
                    holding[row.number] = (holder.id, holder.title)
                } else if let earlier {
                    holding[row.number] = holding[earlier.id]
                    if let group = matched[earlier.id] { groups[group].repeats.append(row) }
                }
                // Another title alone makes no other login, but the vault does not get it.
                if let login = holding[row.number], let title = row.title, title != login.title {
                    preview.lostTitles[row.number] = .init(title: title, login: login.id)
                }
                continue
            }
            // As `UnlockedVault.duplicates(of:)` looks at it; what gets saved stays as the file has it.
            var row = row, duplicates: [Credential]
            if row.draft.kind == .login {
                duplicates = candidates.duplicates(of: (try? row.draft.cleaned()) ?? row.draft).sorted { $0.precedes($1) }
            } else {
                duplicates = candidates.items(like: row.draft)
                if duplicates.isEmpty, let login = asLogins[row.number] {
                    duplicates = candidates.duplicates(of: login.draft).filter { $0.isMade(of: login.draft, as: row.draft.kind) }
                        .sorted { $0.precedes($1) }
                    // An update leaves it a login, so it gets what a login would.
                    if !duplicates.isEmpty {
                        asItems[row.number] = row
                        row = login
                    }
                }
            }
            /// Whether the login lacks of the row only what it cannot take.
            func blocks(_ login: Credential, check: () throws -> Void) rethrows -> Bool {
                try check()
                return saved.lacksOnlyRefused(login.id, of: row)
            }
            /// Whether an update would replace a password of the login that the file no longer has.
            func outdates(_ login: Credential) -> Bool {
                let saved = login.password.value
                return !row.draft.password.isEmpty && !saved.isEmpty && !inFile.contains(saved)
            }
            // The username decides before the website: an update writes the row's over the login's. A login with the
            // row's own address and an outdated password goes before one that would not take the address.
            func closest(check: () throws -> Void) rethrows -> Credential? {
                // These have none of that, and thousands can share a title.
                if row.draft.kind != .login { return duplicates.first }
                let matches = UnlockedVault.byCloseness(duplicates, to: row.draft.username).first ?? []
                let own = matches.filter { saved[$0.id].hasAny(of: row.draft.urls) }
                return try own.first { try blocks($0, check: check) } ?? own.first(where: outdates)
                    ?? duplicates.first { try blocks($0, check: check) } ?? own.first ?? matches.first
            }
            guard let existing = try closest(check: check) else {
                preview.added.append(row)
                preview.addedKinds[row.draft.kind, default: 0] += 1
                continue
            }
            let isBlocked = try blocks(existing, check: check)
            // No row updates a login that a row is left out for.
            if isBlocked { kept.insert(existing.id) }
            matched[row.number] = groups.count
            // Which of several logins a row means, only the user can say.
            // Two cards are not one login, but a row that the login takes nothing of is no other card.
            let isCard = row.draft.isCard && !isBlocked
            if duplicates.count == 1 {
                if let group = joinable[existing.id] {
                    // What the rows before it add counts as saved.
                    if !isCard, groups[group].login?.agrees(with: row) == true {
                        groups[group].login?.take(row)
                        groups[group].rows.append(row)
                        groups[group].isBlocked = groups[group].isBlocked && isBlocked
                        matched[row.number] = group
                        continue
                    }
                } else if !isCard || !kept.contains(existing.id), saved[existing.id].agrees(with: row) {
                    var login = saved[existing.id]
                    login.take(row)
                    joinable[existing.id] = groups.count
                    groups.append(.init(existing: existing, login: login, rows: [row], isBlocked: isBlocked))
                    continue
                }
            }
            groups.append(.init(existing: existing, rows: [row], isBlocked: isBlocked))
        }
        // Completions first: no conflict updates a login that rows complete.
        for group in groups where group.completes { kept.insert(group.existing.id) }
        for group in groups {
            try check()
            let match = try group.match(with: saved[group.existing.id], canUpdate: !kept.contains(group.existing.id),
                                        asItems: asItems, check: check)
            if group.completes {
                preview.completions.append(match)
            } else {
                preview.conflicts.append(match)
                if match.canUpdate { kept.insert(group.existing.id) }
            }
            if !group.repeats.isEmpty { preview.repeats[match.number] = group.repeats.map(\.number) }
        }
        preview.alwaysOmitted = omitted
        preview.findAlike()
        return preview
    }
}

/// The rows that go into one saved login together, or into one new login.
private struct MatchedRows {
    let existing: Credential
    /// The saved login with the rows in it, if they only add to it.
    var login: FilledLogin?
    var rows: [ImportPreview.Addition]
    /// Rows that say the same as one of `rows`, or less.
    var repeats: [ImportPreview.Addition] = []
    /// The login takes nothing of the rows.
    var isBlocked: Bool
    var completes: Bool { login != nil && !isBlocked }

    /// `canUpdate`: no other rows change or keep the login.
    /// `asItems`: rows that are added in another form than they are compared in.
    func match(with saved: FilledLogin, canUpdate: Bool, asItems: [Int: ImportPreview.Addition],
               check: () throws -> Void) rethrows -> ImportPreview.Match {
        let first = rows[0], all = rows + repeats
        var login = self.login ?? saved
        if self.login == nil, canUpdate, !isBlocked { login.take(first, replacing: true) }
        if completes || canUpdate { try login.remember(rows, replacingPasswordOf: existing, check: check) }
        var gained = login.draft
        if login.hasMadeUpTitle { gained.title = "" }
        // Of rows that complete a login, only what it gets.
        let differences = saved.lacks(completes ? gained : first.compared)
        let changes = !canUpdate || !login.addedPasswords.isEmpty || login.draft.differs(from: saved.draft)
        return try .init(
            number: first.number, draft: first.draft, existing: existing, rowCount: rows.count,
            numbers: all.map(\.number),
            otherTitles: Dictionary(uniqueKeysWithValues: all.compactMap { row in
                row.title.flatMap { $0 == existing.title.value ? nil : (row.number, $0) }
            }),
            updated: Self.outcome(of: login, for: all, check: check),
            new: Self.new(of: rows.map { asItems[$0.number] ?? $0 }, for: all.map { asItems[$0.number] ?? $0 }, check: check),
            differences: differences, oldPasswordsLeftOut: login.missingPasswords(of: rows, check: check).count,
            isBlocked: isBlocked, updateChanges: changes, completes: completes,
            canUpdate: completes || canUpdate && changes && !differences.contains(.title))
    }

    private static func outcome(of login: FilledLogin, for rows: [ImportPreview.Addition],
                                check: () throws -> Void) rethrows -> ImportPreview.Match.Outcome {
        let leftOut = try rows.flatMap { row in
            try check()
            return login.leftOut(of: row).map { Omission(row.number, $0) }
        }
        return .init(draft: login.draft, oldPasswords: login.addedPasswords, leftOut: leftOut)
    }

    private static func new(of rows: [ImportPreview.Addition], for all: [ImportPreview.Addition],
                            check: () throws -> Void) rethrows -> ImportPreview.Match.Outcome {
        // Nearly always so, and a new login lacks nothing of its only row.
        guard rows.count > 1 else { return .init(draft: rows[0].draft, oldPasswords: rows[0].history, leftOut: []) }
        // A card first, then a secure note: only a card has a place for what a card holds.
        let rows = [ItemKind.card, .note, .login].flatMap { kind in rows.filter { $0.draft.kind == kind } }
        var login = FilledLogin(new: rows[0])
        for row in rows.dropFirst() {
            try check()
            login.take(row)
        }
        try login.remember(rows, check: check)
        let filled = try outcome(of: login, for: all, check: check)
        var draft = filled.draft
        // One that is in use somewhere is not put away.
        draft.archived = rows.allSatisfy(\.draft.archived)
        let titles = all.compactMap { row in
            row.title.flatMap { $0 == login.draft.title ? nil : Omission(row.number, .title($0)) }
        }
        guard draft.kind != .login else {
            return .init(draft: draft, oldPasswords: filled.oldPasswords, leftOut: filled.leftOut + titles)
        }
        // It shows no password, so one that a login of the file brought becomes a field.
        for old in filled.oldPasswords { draft.add(CustomField(name: "Old password", value: old.password, isSecret: true)) }
        return .init(draft: (try? draft.cleaned()) ?? draft, oldPasswords: [], leftOut: filled.leftOut + titles)
    }
}

/// Logins, by the ID of a saved one or the number of a row, found by their values.
private struct HeldValues<ID: Hashable> {
    /// The title tells two of them apart.
    let titleCounts: Bool
    private var entries: [(id: ID, login: FilledLogin)] = []
    private var indices: [ID: Int] = [:]
    private var byValue: [Value: [Int]] = [:]

    init(titleCounts: Bool) { self.titleCounts = titleCounts }

    /// What an entry must have to hold a row that has it.
    private enum Value: Hashable {
        case title(String), url(String), username(String), password(String), old(String), field(String), tag(String)
        case code(TOTP), noteLine(String), number(String)
    }

    private static func values(_ draft: CredentialDraft) -> [Value] {
        draft.urls.addresses.map { .url($0) } + draft.customFields.map { .field($0.value) } + draft.tags.map { .tag($0) }
            + [(draft.username, Value.username), (draft.password, Value.password)].filter { !$0.0.isEmpty }.map { $1($0) }
            + (draft.hasCardNumber ? [.number(CardNumber(draft.card.number).digits)] : [])
    }

    subscript(id: ID) -> FilledLogin { entries[indices[id]!].login }

    mutating func lacksOnlyRefused(_ id: ID, of row: ImportPreview.Addition) -> Bool {
        entries[indices[id]!].login.lacksOnlyRefused(of: row)
    }

    mutating func insert(_ login: FilledLogin, as id: ID, check: () throws -> Void) rethrows {
        let index = entries.count
        entries.append((id, login))
        indices[id] = index
        let old = Set([login.draft.password] + login.history.map(\.password)).map { Value.old($0) }
        let codes = ([login.draft.totpSecret] + login.draft.codesSetAside).compactMap { TOTP($0) }.map { Value.code($0) }
        let notes = login.draft.notes.lines.map { Value.noteLine($0) }
        for value in Set(Self.values(login.draft)).union(old + codes + notes + [.title(login.draft.title)]) {
            try check()
            byValue[value, default: []].append(index)
        }
    }

    /// How many that share every indexed value with a row are compared with it. In a file made so that all of them do,
    /// each row would be compared with all before it. One that is not found counts as another login: nothing is lost.
    private let maxCandidates = 1000

    /// The first that has every value of `row`, or the first of those that has its title too.
    func holder(of row: ImportPreview.Addition, check: () throws -> Void) rethrows -> (id: ID, title: String)? {
        let draft = row.compared
        // Each of these lists has every entry that could hold the row. The shortest is taken: one password, username or
        // website can be shared by thousands.
        var values = Self.values(draft) + row.history.map { .old($0.password) }
        if let code = TOTP(draft.totpSecret) { values.append(.code(code)) }
        // All of them: many notes can start alike.
        for line in draft.notes.lines { values.append(.noteLine(line)) }
        if titleCounts || draft.isKnownByTitle, !draft.title.isEmpty { values.append(.title(draft.title)) }
        var candidates: [Int]?
        for value in values {
            try check()
            guard let list = byValue[value] else { return nil }
            if candidates.map({ list.count < $0.count }) ?? true { candidates = list }
        }
        var first: (id: ID, title: String)?
        for index in (candidates ?? Array(entries.indices)).prefix(maxCandidates) {
            try check()
            let (id, login) = entries[index]
            guard first == nil || login.draft.title == draft.title, login.draft.kind == draft.kind,
                  // Of two in one file, one of which is in use, that one is not taken for the other.
                  !titleCounts || login.draft.archived == draft.archived
            else { continue }
            if login.lacks(draft, titleCounts: titleCounts).isEmpty, login.holds(row.history) {
                if draft.title.isEmpty || login.draft.title == draft.title { return (id, login.draft.title) }
                first = first ?? (id, login.draft.title)
            }
        }
        return first
    }
}

/// `UnlockedVault.duplicates(of:)` for many drafts: it compares the username, and then the websites, or without a
/// website the title with the title and the parts of the host.
private struct DuplicateIndex {
    /// By host, and by every domain the host is a subdomain of.
    private var byHost: [String: [Credential]] = [:], bySubdomain: [String: [Credential]] = [:]
    private var byName: [String: [Credential]] = [:]
    /// Secure notes and cards by title, in the order they were inserted, and cards by number.
    private var byTitle: [ItemKind: [String: [Credential]]] = [:], byNumber: [String: [Credential]] = [:]
    private var withoutNumber: [String: [Credential]] = [:]
    /// Secure notes by their text.
    private var byText: [String: [Credential]] = [:]

    mutating func insert(_ login: Credential) {
        guard login.kind == .login else {
            let title = login.title.value.lowercased()
            byTitle[login.kind, default: [:]][title, default: []].append(login)
            if login.kind == .note { byText[login.notes.value, default: []].append(login) }
            guard let digits = login.card.map({ CardNumber($0.number.value).digits }) else { return }
            if digits.isEmpty { withoutNumber[title, default: []].append(login) } else { byNumber[digits, default: []].append(login) }
            return
        }
        let user = login.username.value.usernameKey
        var names: Set<String> = [login.title.value.lowercased()]
        let hosts = Set(login.urls.value.addresses.compactMap { URLMatcher.site($0)?.host })
        var domains: Set<String> = []
        for host in hosts {
            byHost["\(user)\n\(host)", default: []].append(login)
            domains.formUnion(URLMatcher.parents(of: host))
            names.insert(host)
            names.formUnion(host.split(separator: ".").dropLast().map(String.init))
        }
        for domain in domains { bySubdomain["\(user)\n\(domain)", default: []].append(login) }
        for name in names { byName["\(user)\n\(name)", default: []].append(login) }
    }

    /// The secure notes or cards that `draft` is taken for, found without a look at each: thousands can share a title.
    func items(like draft: CredentialDraft) -> [Credential] {
        let title = draft.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // That title says only that it has none.
        if draft.kind == .note, title == CredentialDraft.untitledNote.lowercased() {
            return draft.notes.isEmpty ? [] : byText[draft.notes] ?? []
        }
        guard draft.hasCardNumber else { return title.isEmpty ? [] : byTitle[draft.kind]?[title] ?? [] }
        // The same number goes before the same title on a card whose number is not known.
        return byNumber[CardNumber(draft.card.number).digits] ?? (title.isEmpty ? [] : withoutNumber[title] ?? [])
    }

    func duplicates(of draft: CredentialDraft) -> [Credential] {
        let user = draft.username.usernameKey
        let hosts = draft.urls.compactMap { URLMatcher.site($0)?.host }
        var found: [UUID: Credential] = [:]
        guard !hosts.isEmpty else {
            let title = draft.title.lowercased()
            let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
            // Nothing tells it from others without a name.
            guard !name.isEmpty || !user.isEmpty else { return [] }
            for key in [title, name, URLMatcher.withoutWWW(name)] {
                for login in byName["\(user)\n\(key)"] ?? [] { found[login.id] = login }
            }
            return UnlockedVault.duplicates(of: draft, among: Array(found.values))
        }
        for host in hosts {
            let same = "\(user)\n\(host)"
            var logins = (byHost[same] ?? []) + (bySubdomain[same] ?? [])
            for domain in URLMatcher.parents(of: host) { logins += byHost["\(user)\n\(domain)"] ?? [] }
            for login in logins { found[login.id] = login }
        }
        return Array(found.values)
    }
}

private extension Credential {
    /// Whether this is a login that version 0.1 made of a secure note or card: it has the tag for it, and no one-time code
    /// but that of `draft`, the item as such a login.
    func isMade(of draft: CredentialDraft, as kind: ItemKind) -> Bool {
        ImportItem.tag(of: kind).map(tags.value.contains) == true
            && (totpSecret.value.isEmpty || totpSecret.value.isSameCode(as: draft.totpSecret))
    }
}
