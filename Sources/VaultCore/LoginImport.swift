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
    public enum What: Sendable, Equatable {
        /// An http address, kept from a login that has an https one.
        case address(String)
        /// So many old passwords that the history has no place for.
        case oldPasswords(Int)
        /// The title of the row, where the login keeps another.
        case title(String)
        /// The whole row, which the user left out, or which only repeats one the user left out.
        case skipped
        case unreadable
        /// Nothing in it that can be imported.
        case empty
        case attachment(String)
        case trashed
        /// A key of the item that the format does not describe. Only its name is told, never what it holds.
        case unknown(String)
        /// A column of the file that the user left out.
        case column(String)

        /// The place of this kind in a list of omissions: what only the file may still hold comes first.
        public var rank: Int {
            switch self {
            case .address: 0
            case .oldPasswords: 1
            case .title: 2
            case .skipped: 3
            case .unreadable: 4
            case .empty: 5
            case .attachment: 6
            case .unknown: 7
            case .trashed: 8
            case .column: 9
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
    let keptColumns: [String], leftOut: [String]
    /// The numbers of the rows with a one-time-code value that is kept in a secret custom field, not as the code.
    let unusableCodes: [Int]
    /// What each item is called, by its number. Empty where rows are told apart by their numbers.
    var names: [Int: String] = [:]
    /// The numbers of the items in the trash, which are left out.
    var trashed: [Int] = []
    var attachments: [ImportAttachment] = []
    /// What the items hold that the reader does not know, by name.
    var unknown: [Omission] = []
    var isFromOnePassword = false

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

        /// The title the file gives the row, if it gives one.
        var title: String? { madeUpTitle || draft.title.isEmpty ? nil : draft.title }

        /// The draft as saved logins are compared with it: a title the file does not give tells nothing apart.
        var compared: CredentialDraft {
            var draft = draft
            if madeUpTitle { draft.title = "" }
            return draft
        }

        /// This row and `other`, which completes the same login, as one.
        fileprivate func joined(with other: Addition) -> Addition {
            var draft = draft.taking(other.draft)
            // `taking` leaves out what a login may not get. The login that both go to says that, not this row.
            draft.urls = self.draft.urls + other.draft.urls.filter { !self.draft.urls.contains($0) }
            if madeUpTitle, let title = other.title { draft.title = title }
            var seen: Set<Data> = [Data(draft.password.utf8)]
            let history = (history + other.history).sorted { $0.stamp > $1.stamp }
                .filter { seen.insert(Data($0.password.utf8)).inserted }
            return Addition(number: number, draft: draft, history: history,
                            madeUpTitle: madeUpTitle && other.title == nil)
        }
    }

    /// The parts of a row that a login can leave out.
    fileprivate struct Part: Equatable, Sendable {
        let number: Int, urls: [String], oldPasswords: Int
        /// The one the file gives it, if any.
        let title: String?

        init(_ row: Addition) {
            (number, urls, oldPasswords, title) = (row.number, row.draft.urls, row.history.count, row.title)
        }
    }

    /// A row that the duplicate check matches with a saved login, which it is not the same as. The rows that complete one
    /// login are one match, with the number of the first and the values of all.
    public struct Match: Identifiable, Sendable {
        public let number: Int
        public let draft: CredentialDraft
        public var history: [PasswordHistoryEntry] = []
        /// What the login takes of `draft`.
        fileprivate let update: CredentialDraft
        /// The rows of the match.
        fileprivate let parts: [Part]
        /// How many rows of the file it is.
        public var rowCount: Int { parts.count }
        /// The login an update would change.
        public let existing: Credential
        /// The fields in which the row has what the login does not, and whether it has older passwords besides.
        public let differences: [ImportField]
        public let addsOldPasswords: Bool
        /// The http addresses of the row that completing or updating does not add, and how many of its old passwords
        /// the history then has no place for.
        public let barred: [String]
        public let oldPasswordsLeftOut: Int
        /// The title the file gives the row, if it gives one.
        let ownTitle: String?
        /// The row's title, if completing or updating leaves the login another.
        public var lostTitle: String? {
            existing.title.value.isEmpty || ownTitle == existing.title.value ? nil : ownTitle
        }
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
        public fileprivate(set) var canUpdate = true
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
    public let isFromOnePassword: Bool
    /// The columns whose values go into secret custom fields, and those that are not imported.
    public let keptColumns: [String], leftOut: [String]
    /// The numbers of the rows with a one-time-code value that goes into a secret custom field.
    public let unusableCodes: [Int]
    /// The numbers of the rows that have nothing to import.
    public let empty: [Int]
    public fileprivate(set) var added: [Addition] = []
    /// The rows that add to a saved login.
    public fileprivate(set) var completions: [Match] = []
    public fileprivate(set) var conflicts: [Match] = []
    /// The numbers of the rows that are skipped because nothing would be lost.
    public fileprivate(set) var alreadySaved: [Int] = []
    /// Of those, the ones that only repeat a row that matches a login, by that row's number.
    public fileprivate(set) var repeats: [Int: [Int]] = [:]
    /// What those rows hold, by their numbers.
    fileprivate var repeated: [Int: Part] = [:]
    /// The titles of rows that the vault's login has under another.
    fileprivate var lostTitles: [Int: LostTitle] = [:]
    public let unreadable: [Int]
    /// What each item is called, by its number. Empty where rows are told apart by their numbers.
    public let names: [Int: String]
    /// The username of each row that has one.
    public let usernames: [Int: String]
    public let trashed: Int
    public let attachments: [ImportAttachment]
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
        // The titles the matches give to logins that have none.
        var given: [UUID: Set<String>] = [:]
        var titles = lostTitles
        for match in completions + conflicts {
            let choice = match.allowed(choices[match.number] ?? match.defaultChoice)
            // Nearly every match leaves nothing behind, and there can be thousands.
            if match.parts.count == 1, choice == .add || choice == .update && match.barred.isEmpty
                && match.oldPasswordsLeftOut == 0 && repeats[match.number] == nil && match.lostTitle == nil
                && !match.existing.title.value.isEmpty {
                continue
            }
            let parts = match.parts + (repeats[match.number] ?? []).compactMap { repeated[$0] }
            /// What the login does not take of the match's row, and of the rows that say the same or less.
            func leftOut() {
                for part in parts {
                    list += match.barred.filter(part.urls.contains).map { .init(part.number, .address($0)) }
                    let old = min(match.oldPasswordsLeftOut, part.oldPasswords)
                    if old > 0 { list.append(.init(part.number, .oldPasswords(old))) }
                    if let title = part.title, title != match.existing.title.value {
                        titles[part.number] = .init(title: title, login: match.existing.id)
                    }
                }
            }
            if choice == .update, match.existing.title.value.isEmpty, !match.draft.title.isEmpty {
                given[match.existing.id, default: []].insert(match.draft.title)
            }
            switch choice {
            case .add:
                // One new login for all rows of the match.
                let left = match.history.count - Credential.historyLimit
                for part in parts {
                    if left > 0, part.oldPasswords > 0 {
                        list.append(.init(part.number, .oldPasswords(min(left, part.oldPasswords))))
                    }
                    if let title = part.title, title != match.draft.title { list.append(.init(part.number, .title(title))) }
                }
            // The login has everything else of a blocked row, so only what it cannot take is missing.
            case .skip where match.isBlocked: leftOut()
            case .skip: list += parts.map { .init($0.number, .skipped) }
            case .update: leftOut()
            }
        }
        for (number, lost) in titles where given[lost.login]?.contains(lost.title) != true {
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
            case .add: batch.added.append(.init(draft: match.draft, oldPasswords: match.history))
            case .update:
                batch.updated.append(.init(id: match.existing.id, draft: match.update, oldPasswords: match.history))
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
                && a.barred == b.barred && a.oldPasswordsLeftOut == b.oldPasswordsLeftOut
                && a.isBlocked == b.isBlocked && a.parts == b.parts
                && a.existing.title.value == b.existing.title.value
        }
        return added.map(\.number) == other.added.map(\.number) && alreadySaved == other.alreadySaved
            && alwaysOmitted == other.alwaysOmitted
            && lostTitles == other.lostTitles && repeats == other.repeats && repeated == other.repeated
            && completions.elementsEqual(other.completions, by: same) && conflicts.elementsEqual(other.conflicts, by: same)
    }
}

public enum ConflictChoice: CaseIterable, Sendable {
    case add, update, skip
}

extension LoginImport {
    /// Compares with `logins`, the vault's. Takes them rather than the vault, so that it can run off the main actor.
    public func preview(against logins: [Credential]) -> ImportPreview {
        var preview = ImportPreview(sourceName: sourceName, isFromOnePassword: isFromOnePassword,
                                    keptColumns: keptColumns, leftOut: leftOut, unusableCodes: unusableCodes,
                                    empty: empty, unreadable: unreadable, names: names,
                                    usernames: Dictionary(rows.compactMap {
                                        $0.draft.username.isEmpty ? nil : ($0.number, $0.draft.username)
                                    }, uniquingKeysWith: { first, _ in first }),
                                    trashed: trashed.count,
                                    attachments: attachments, alwaysOmitted: [])
        var omitted = leftOut.map { Omission(nil, .column($0)) }
        omitted += unreadable.map { .init($0, .unreadable) } + empty.map { .init($0, .empty) }
        omitted += trashed.map { .init($0, .trashed) } + attachments.map { .init($0.number, .attachment($0.file)) }
        omitted += unknown
        omitted += rows.compactMap {
            $0.droppedOldPasswords > 0 ? .init($0.number, .oldPasswords($0.droppedOldPasswords)) : nil
        }
        var held = HeldValues(), candidates = DuplicateIndex()
        // In a set order, so that of several logins that have a row the same one is taken every time.
        for login in logins.sorted(by: { $0.precedes($1) }) {
            held.insert(CredentialDraft(comparing: login), history: login.passwordHistory, as: .login(login.id))
            candidates.insert(login)
        }
        // The logins that rows of the file have as they are saved now.
        var kept: Set<UUID> = []
        // The logins that rows complete: with what those add, and the rows.
        var completed: [UUID: (after: CredentialDraft, rows: [ImportPreview.Addition])] = [:]
        // The number of the match that each matched row belongs to.
        var matched: [Int: Int] = [:]
        var completions: [Credential] = []
        // The saved login that has each row that one holds, itself or through the row it repeats.
        var holding: [Int: (id: UUID, title: String)] = [:]
        // A password that a row of the file has is not outdated.
        let inFile = Set(rows.map(\.draft.password))
        // Looked up before any row is matched: a login the file has as it is stands for that item, also for the rows
        // before it, and no other item changes what it has.
        let holders = rows.map { held.holder(of: $0) }
        for case (.login(let id), _)? in holders { kept.insert(id) }
        for (row, savedHolder) in zip(rows, holders) {
            // A login that has everything goes before the rows read so far.
            if let (holder, saved) = savedHolder ?? held.holder(of: row) {
                preview.alreadySaved.append(row.number)
                switch holder {
                case .login(let id):
                    holding[row.number] = (id, saved.title)
                    // A later row can say the same as this one, on this import as on the next.
                    if !isOwnFile { held.insert(row.draft, history: row.history, as: .row(row.number)) }
                case .row(let number):
                    holding[row.number] = holding[number]
                    if let match = matched[number] {
                        preview.repeats[match, default: []].append(row.number)
                        preview.repeated[row.number] = .init(row)
                    }
                }
                // Another title alone makes no other login, but the vault does not get it.
                if let login = holding[row.number], let title = row.title, title != login.title {
                    preview.lostTitles[row.number] = .init(title: title, login: login.id)
                }
                continue
            }
            // Two logins of VaultKeep's file that look alike were two logins of the vault it came from.
            if !isOwnFile { held.insert(row.draft, history: row.history, as: .row(row.number)) }
            // As `UnlockedVault.duplicates(of:)` looks at it; what gets saved stays as the file has it.
            let draft = (try? row.draft.cleaned()) ?? row.draft
            let duplicates = UnlockedVault.duplicates(of: draft, among: candidates.candidates(for: draft))
                .sorted { $0.precedes($1) }
            /// Whether the login lacks of the row only what it cannot take.
            func blocks(_ login: Credential) -> Bool {
                let saved = CredentialDraft(comparing: login), history = login.passwordHistory
                return saved.lacks(row.compared, titleCounts: false, exceptBarred: true).isEmpty
                    && (history.count >= Credential.historyLimit || saved.holds(row.history, history: history))
            }
            /// Whether an update would replace a password of the login that the file no longer has.
            func outdates(_ login: Credential) -> Bool {
                let saved = login.password.value
                return !row.draft.password.isEmpty && !saved.isEmpty && !inFile.contains(saved)
            }
            // The username decides before the website: an update writes the row's over the login's. A login with the
            // row's own address and an outdated password goes before one that would not take the address.
            let matches = UnlockedVault.byCloseness(duplicates, to: row.draft.username).first ?? []
            let own = matches.filter { !Set($0.urls.value.addresses).isDisjoint(with: row.draft.urls) }
            guard let existing = own.first(where: blocks) ?? own.first(where: outdates) ?? duplicates.first(where: blocks)
                ?? own.first ?? matches.first
            else {
                preview.added.append(row)
                continue
            }
            let isBlocked = blocks(existing)
            // No row updates a login that a row is left out for.
            if isBlocked { kept.insert(existing.id) }
            matched[row.number] = row.number
            let saved = CredentialDraft(comparing: existing)
            // Which of several logins a row means, only the user can say.
            if !isBlocked, duplicates.count == 1, saved.isCompleted(by: row, history: existing.passwordHistory) {
                // Without a username and password a row can be another card than the one the login already is.
                let isCard = row.draft.username.isEmpty && row.draft.password.isEmpty
                if let after = completed[existing.id]?.after {
                    // What the rows before it add counts as saved.
                    if !isCard, after.agrees(with: row.compared) {
                        completed[existing.id]?.after = after.completed(by: row.draft)
                        completed[existing.id]?.rows.append(row)
                        matched[row.number] = completed[existing.id]?.rows[0].number
                        continue
                    }
                } else if !isCard || !kept.contains(existing.id) {
                    completed[existing.id] = (saved.completed(by: row.draft), [row])
                    completions.append(existing)
                    continue
                }
            }
            preview.conflicts.append(match([row], existing, isBlocked: isBlocked, completes: false))
        }
        preview.completions = completions.map {
            match(completed[$0.id]?.rows ?? [], $0, isBlocked: false, completes: true)
        }
        for index in preview.conflicts.indices {
            let conflict = preview.conflicts[index]
            preview.conflicts[index].canUpdate = conflict.updateChanges && !conflict.differences.contains(.title)
                && completed[conflict.existing.id] == nil && kept.insert(conflict.existing.id).inserted
        }
        preview.alwaysOmitted = omitted
        preview.findAlike()
        return preview
    }

    private func match(_ rows: [ImportPreview.Addition], _ existing: Credential, isBlocked: Bool,
                       completes: Bool) -> ImportPreview.Match {
        let saved = CredentialDraft(comparing: existing), history = existing.passwordHistory
        func joined(_ rows: [ImportPreview.Addition]) -> ImportPreview.Addition {
            rows.dropFirst().reduce(rows[0]) { $0.joined(with: $1) }
        }
        let row = joined(rows)
        let news = completes ? joined(rows.map {
            .init(number: $0.number, draft: saved.news(of: $0.draft), madeUpTitle: $0.madeUpTitle)
        }) : row
        let replaces = !row.draft.password.isEmpty && !saved.password.isEmpty
            && !row.draft.password.hasSameBytes(as: saved.password)
        // The old passwords are looked for, and find room, in the login as the new password leaves it.
        var after = saved
        if !row.draft.password.isEmpty { after.password = row.draft.password }
        let kept = replaces ? existing.historyAfterReplacingPassword() : history
        let unfit = after.unfit(row.history, history: kept)
        let fits = after.missing(row.history, history: kept) > unfit
        return .init(
            number: row.number, draft: row.draft, history: row.history, update: news.draft, parts: rows.map { .init($0) },
            existing: existing,
            // What completing does not add is not said to be added.
            differences: saved.lacks(news.compared, titleCounts: false, exceptBarred: completes),
            addsOldPasswords: fits, barred: saved.barred(row.draft.urls), oldPasswordsLeftOut: unfit,
            ownTitle: row.title,
            isBlocked: isBlocked, updateChanges: fits || saved.taking(row.draft).differs(from: saved),
            completes: completes)
    }
}

private extension CredentialDraft {
    /// Whether `addition` only adds to this saved login, and adds something.
    func isCompleted(by addition: ImportPreview.Addition, history: [PasswordHistoryEntry]) -> Bool {
        let row = addition.compared
        let addsOld = history.count < Credential.historyLimit && !holds(addition.history, history: history)
        return agrees(with: row) && (addsOld || completed(by: row).differs(from: self))
    }

    /// What this saved login takes of `row` when it completes it. That replaces nothing: the login can have another
    /// code, and hold the row's as a secret field.
    func news(of row: CredentialDraft) -> CredentialDraft {
        var row = row
        if row.isOtherCode(than: totpSecret) { row.totpSecret = "" }
        if notes.holdsNotes(row.notes) { row.notes = "" }
        return row
    }

    func completed(by row: CredentialDraft) -> CredentialDraft { taking(news(of: row)) }

    /// Whether nothing that both have differs, and this saved login holds `row` once completed by it, but for what a
    /// completion never adds.
    func agrees(with row: CredentialDraft) -> Bool {
        guard row.username.isEmpty || username.isEmpty || row.username.hasSameBytes(as: username),
              row.password.isEmpty || password.isEmpty || row.password.hasSameBytes(as: password),
              row.totpSecret.isEmpty || totpSecret.isEmpty || row.totpSecret.isSameCode(as: totpSecret)
                || holdsSetAside(row.totpSecret),
              notes.isEmpty || notes.holdsNotes(row.notes)
        else { return false }
        // Without a username and password it is the other values that tell two cards apart.
        if row.username.isEmpty, row.password.isEmpty {
            let fields = Dictionary(grouping: customFields, by: \.name)
            guard row.customFields.allSatisfy({ fields[$0.name] == nil || holds($0) }) else { return false }
        }
        return completed(by: row).lacks(row, titleCounts: false, exceptBarred: true).isEmpty
    }

    /// The addresses of `urls` that this saved login lacks and does not get.
    func barred(_ urls: [String]) -> [String] { urls.filter { !self.urls.contains($0) && mustNotRemember($0) } }

    /// Whether these passwords are the login's: its password or one of `history`.
    func holds(_ old: [PasswordHistoryEntry], history: [PasswordHistoryEntry]) -> Bool {
        old.allSatisfy { has($0, history: history) }
    }

    /// How many of `old` the login lacks.
    func missing(_ old: [PasswordHistoryEntry], history: [PasswordHistoryEntry]) -> Int {
        old.count { !has($0, history: history) }
    }

    /// How many of those find no free place.
    func unfit(_ old: [PasswordHistoryEntry], history: [PasswordHistoryEntry]) -> Int {
        max(0, missing(old, history: history) - max(0, Credential.historyLimit - history.count))
    }

    private func has(_ old: PasswordHistoryEntry, history: [PasswordHistoryEntry]) -> Bool {
        old.password.hasSameBytes(as: password) || history.contains { $0.password.hasSameBytes(as: old.password) }
    }
}

private extension CredentialDraft {
    /// The values of a saved login as a row is compared with them.
    init(comparing login: Credential) {
        self.init(login)
        urls = urls.addresses
    }

    /// The fields of `row` whose value this login does not have. Skipping the row loses nothing if there are none.
    /// Another title alone does not count, unless the title is what tells such a row apart: `titleCounts`, or the row
    /// has no website, or neither a username nor a password. `exceptBarred` passes over the addresses the login does
    /// not get.
    func lacks(_ row: CredentialDraft, titleCounts: Bool, exceptBarred: Bool = false) -> [ImportField] {
        var fields: [ImportField] = []
        if titleCounts || row.urls.isEmpty || row.username.isEmpty && row.password.isEmpty, !row.title.isEmpty,
           row.title != title {
            fields.append(.title)
        }
        if !row.urls.allSatisfy({ urls.contains($0) || exceptBarred && mustNotRemember($0) }) { fields.append(.url) }
        if !row.username.isEmpty, !row.username.utf8.elementsEqual(username.utf8) { fields.append(.username) }
        // By bytes: Swift takes two spellings of an accented letter for the same, a website does not.
        if !row.password.isEmpty, !row.password.utf8.elementsEqual(password.utf8) { fields.append(.password) }
        // An update that kept the saved code added the row's as a secret field.
        if !row.totpSecret.isEmpty, !row.totpSecret.isSameCode(as: totpSecret),
           totpSecret.isEmpty || !holdsSetAside(row.totpSecret) {
            fields.append(.totp)
        }
        if !notes.holdsNotes(row.notes) { fields.append(.notes) }
        if !row.customFields.allSatisfy(holds) { fields.append(.customFields) }
        if !row.tags.allSatisfy(tags.contains) { fields.append(.tags) }
        if row.favorite, !favorite { fields.append(.favorite) }
        return fields
    }
}

/// The values of the vault's logins and of the rows read so far, found by one of them.
private struct HeldValues {
    enum Holder {
        case login(UUID)
        case row(Int)
    }

    private var entries: [(draft: CredentialDraft, history: [PasswordHistoryEntry], holder: Holder)] = []
    private var byPassword: [String: [Int]] = [:], byUsername: [String: [Int]] = [:], byURL: [String: [Int]] = [:]
    private var byTitle: [String: [Int]] = [:]

    mutating func insert(_ draft: CredentialDraft, history: [PasswordHistoryEntry], as holder: Holder) {
        let index = entries.count
        entries.append((draft, history, holder))
        byPassword[draft.password, default: []].append(index)
        byUsername[draft.username, default: []].append(index)
        byTitle[draft.title, default: []].append(index)
        for url in draft.urls { byURL[url, default: []].append(index) }
    }

    /// The first that has every value of `row`, with what it has. The vault's logins were put in first.
    func holder(of row: ImportPreview.Addition) -> (Holder, CredentialDraft)? {
        let draft = row.compared
        // Any of these lists has every entry that could hold the row. The shortest is taken: one password, username or
        // website can be shared by thousands.
        var lists: [[Int]] = draft.urls.map { byURL[$0] ?? [] }
        if !draft.password.isEmpty { lists.append(byPassword[draft.password] ?? []) }
        if !draft.username.isEmpty { lists.append(byUsername[draft.username] ?? []) }
        // Without either of those the title counts, so that thousands of notes are not each compared with all.
        if draft.password.isEmpty, draft.username.isEmpty, !draft.title.isEmpty { lists.append(byTitle[draft.title] ?? []) }
        let indices = lists.min { $0.count < $1.count } ?? Array(entries.indices)
        // Of several that have the values, the one that has the title too.
        var first: (Holder, CredentialDraft)?
        for index in indices {
            var isFromFile = false
            if case .row = entries[index].holder { isFromFile = true }
            // A login that has everything goes before a row of the file.
            if isFromFile, case .login = first?.0 { break }
            let entry = entries[index]
            guard first == nil || entry.draft.title == draft.title else { continue }
            if entry.draft.lacks(draft, titleCounts: isFromFile).isEmpty,
               entry.draft.holds(row.history, history: entry.history) {
                if draft.title.isEmpty || entry.draft.title == draft.title { return (entry.holder, entry.draft) }
                first = (entry.holder, entry.draft)
            }
        }
        return first
    }
}

/// Narrows the logins the duplicate check has to look at. It must leave out none the check could match, which compares
/// the username, and then the websites, or without a website the title with the title and the parts of the host.
private struct DuplicateIndex {
    /// By host, and by every domain the host is a subdomain of.
    private var byHost: [String: [Credential]] = [:], bySubdomain: [String: [Credential]] = [:]
    private var byName: [String: [Credential]] = [:]

    mutating func insert(_ login: Credential) {
        let user = login.username.value.usernameKey
        var names: Set<String> = [login.title.value.lowercased()]
        let hosts = Set(login.urls.value.addresses.compactMap { URLMatcher.site($0)?.host })
        var domains: Set<String> = []
        for host in hosts {
            byHost["\(user)\n\(host)", default: []].append(login)
            domains.formUnion(Self.parents(of: host))
            names.insert(host)
            names.formUnion(host.split(separator: ".").dropLast().map(String.init))
        }
        for domain in domains { bySubdomain["\(user)\n\(domain)", default: []].append(login) }
        for name in names { byName["\(user)\n\(name)", default: []].append(login) }
    }

    func candidates(for draft: CredentialDraft) -> [Credential] {
        let user = draft.username.usernameKey
        let hosts = draft.urls.compactMap { URLMatcher.site($0)?.host }
        var found: [UUID: Credential] = [:]
        if hosts.isEmpty {
            let title = draft.title.lowercased()
            let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
            for key in [title, name, URLMatcher.withoutWWW(name)] {
                for login in byName["\(user)\n\(key)"] ?? [] { found[login.id] = login }
            }
        }
        for host in hosts {
            let same = "\(user)\n\(host)"
            var logins = (byHost[same] ?? []) + (bySubdomain[same] ?? [])
            for domain in Self.parents(of: host) { logins += byHost["\(user)\n\(domain)"] ?? [] }
            for login in logins { found[login.id] = login }
        }
        return Array(found.values)
    }

    /// The domains `host` is a subdomain of: "a.b.c" has "b.c" and "c".
    private static func parents(of host: String) -> [String] {
        var labels = host.split(separator: ".")[...], parents: [String] = []
        while labels.count > 1 {
            labels.removeFirst()
            parents.append(labels.joined(separator: "."))
        }
        return parents
    }
}
