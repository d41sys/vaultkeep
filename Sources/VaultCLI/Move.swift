import ArgumentParser
import Foundation
import VaultCore

/// The items of a command that moves them.
struct MoveOptions: ParsableArguments {
    @Argument(help: "The full title of a login, secure note or card, ignoring case, or its identifier. Several can be given, and are moved together or not at all.")
    var items: [String]

    @Option(help: "Only the login with this username. Takes one item.")
    var username: String?

    @Option(help: "Only items of this kind: login, note or card.")
    var kind: ItemKind?

    @Flag(help: "Print JSON.")
    var json = false

    func validate() throws {
        if items.contains(where: \.isEmpty) { throw ValidationError("<items> has an empty title.") }
        if username != nil, items.count > 1 { throw ValidationError("--username can be given for one item only.") }
    }

    /// Prints the identifiers, and says `done` of how many on standard error.
    func move(to place: ItemPlace, done: (String) -> String) throws {
        let names = items.map { LoginName($0, username: username, kind: kind) }
        switch try AppConnection.send(.move(names, to: place)) {
        case .moved(let moved):
            if json {
                try Output.json(moved)
            } else {
                for item in moved { try Output.write(item.id.uuidString) }
            }
            let count = moved.count(where: \.changed)
            // Without standard error there is nobody to tell.
            try? Output.write(count == 0 ? "Nothing was changed: already done."
                                         : done(count == 1 ? "1 item" : "\(count) items"), to: .standardError)
        case .valueFailed(let index, let error) where items.indices.contains(index):
            try? Output.write(["Nothing was changed, because of “\(items[index])”:"], to: .standardError)
            throw AppConnection.fail(error)
        default:
            throw AppConnection.unexpectedAnswer()
        }
    }
}

private let moveDiscussion = """
    Only identifiers are printed. If one name matches no item, or more than one, nothing is changed. Needs VaultKeep \
    running and unlocked, with command-line access turned on, and your approval
    """

struct Archive: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Put items in the archive.",
        discussion: "An item in the archive is not listed with the others, filled in or suggested. " + moveDiscussion
            + " of the terminal.")

    @OptionGroup var options: MoveOptions

    func run() throws {
        try options.move(to: .archive) { "Put \($0) in the archive. To take them out again: vaultkeep unarchive" }
    }
}

struct Unarchive: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Take items out of the archive.", discussion: moveDiscussion + " of the terminal.")

    @OptionGroup var options: MoveOptions

    func run() throws {
        try options.move(to: .list) { "Took \($0) out of the archive." }
    }
}

struct Delete: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Move items to Recently Deleted.",
        discussion: "They stay there for 30 days, and can be put back in the app. No command removes them for good. "
            + moveDiscussion + " of each delete, also in a terminal that is approved already.")

    @OptionGroup var options: MoveOptions

    func run() throws {
        try options.move(to: .recentlyDeleted) { "Moved \($0) to Recently Deleted for 30 days. To put them back, open VaultKeep." }
    }
}
