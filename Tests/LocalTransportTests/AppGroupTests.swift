import Testing
@testable import LocalTransport

/// What a program's signature and bundle say, and the group it takes from them.
@Suite struct AppGroupTests {
    private let team = "TEAMID1234.dev.vaultkeep"

    @Test func aSignedProgramTakesTheGroupOfItsSignature() {
        // The app and its extension also name it; the browser host and the command do not.
        #expect(AppGroup.choose(signed: [team], named: team) == team)
        #expect(AppGroup.choose(signed: [team], named: nil) == team)
        #expect(AppGroup.choose(signed: ["TEAMID1234.other", team], named: team) == team)
    }

    @Test func aSignatureWithAGroupNeverMeansApplicationSupport() {
        #expect(AppGroup.choose(signed: [team], named: "group.dev.vaultkeep") == team)
    }

    @Test func aProgramWhoseSignatureGrantsNoneHasNone() {
        #expect(AppGroup.choose(signed: [], named: nil) == nil)
        #expect(AppGroup.choose(signed: [], named: team) == nil)
    }

    @Test func anEmptyTeamIdentifierIsNoGroup() {
        #expect(AppGroup.choose(signed: [".dev.vaultkeep"], named: ".dev.vaultkeep") == nil)
        #expect(AppGroup.choose(signed: [""], named: "") == nil)
    }

    @Test func whereTheSignatureCannotBeReadTheBundleSays() {
        #expect(AppGroup.choose(signed: nil, named: "group.dev.vaultkeep") == "group.dev.vaultkeep")
        #expect(AppGroup.choose(signed: nil, named: nil) == nil)
    }
}
