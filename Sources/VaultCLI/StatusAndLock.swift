import ArgumentParser
import Foundation
import VaultCore

struct Status: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Say whether the vault is locked.",
        discussion: "Needs VaultKeep running with command-line access turned on. Needs no approval.")

    @Flag(help: "Print JSON.")
    var json = false

    func run() throws {
        guard case .status(let status) = try AppConnection.send(.status) else { throw AppConnection.unexpectedAnswer() }
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            print(String(decoding: try encoder.encode(status), as: UTF8.self))
        } else {
            print("Vault: \(status.vault.rawValue)")
            print("Terminal approved: \(status.grant ? "yes" : "no")")
        }
    }
}

struct Lock: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Lock the vault.",
        discussion: "Needs VaultKeep running with command-line access turned on. Needs no approval.")

    func run() throws {
        guard case .locked = try AppConnection.send(.lock) else { throw AppConnection.unexpectedAnswer() }
    }
}
