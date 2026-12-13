import Testing
@testable import VaultCore

@Suite struct FormValidationTests {
    // MARK: - MasterPasswordPolicy

    @Test func minimumLengthIsEight() {
        #expect(MasterPasswordPolicy.minimumLength == 8)
    }

    @Test(arguments: ["", "a", "1234567", "       "])
    func rejectsPasswordsShorterThanMinimum(password: String) {
        #expect(MasterPasswordPolicy.validate(password: password, confirmation: password) == .tooShort)
    }

    @Test(arguments: [
        "        ",
        "            ",
        "\t\t\t\t\t\t\t\t",
        " \t\n\r \t\n\r",
    ])
    func rejectsWhitespaceOnlyPasswords(password: String) {
        #expect(MasterPasswordPolicy.validate(password: password, confirmation: password) == .whitespaceOnly)
        #expect(MasterPasswordPolicy.validate(password: password, confirmation: "") == .whitespaceOnly)
    }

    @Test func rejectsMismatchedConfirmation() {
        #expect(MasterPasswordPolicy.validate(password: "abcdefgh", confirmation: "abcdefgi") == .mismatch)
        #expect(MasterPasswordPolicy.validate(password: "correct horse", confirmation: "") == .mismatch)
        #expect(MasterPasswordPolicy.validate(password: "  passphrase  ", confirmation: "passphrase") == .mismatch)
    }

    @Test(arguments: [
        "abcdefgh",
        "correct horse battery staple",
        "  leading and trailing spaces  ",
        "p@ss w0rd 1234",
    ])
    func acceptsValidPasswordsAndPassphrases(password: String) {
        #expect(MasterPasswordPolicy.validate(password: password, confirmation: password) == nil)
    }

    // MARK: - EditorDirtyState

    @Test func cleanDraftHasNoUnsavedChanges() {
        let empty = CredentialDraft()
        #expect(!EditorDirtyState.hasUnsavedChanges(original: empty, current: empty))

        let populated = CredentialDraft(
            title: "Example",
            urls: ["https://example.com"],
            username: "user@example.com",
            password: "secret",
            notes: "Note",
            totpSecret: "JBSWY3DPEHPK3PXP",
            customFields: [CustomField(name: "PIN", value: "1234", isSecret: true)],
            tags: ["work"],
            favorite: true
        )
        #expect(!EditorDirtyState.hasUnsavedChanges(original: populated, current: populated))
    }

    @Test func detectsUnsavedChangesAcrossEveryField() {
        let base = CredentialDraft(
            title: "Example",
            urls: ["https://example.com"],
            username: "user@example.com",
            password: "secret",
            notes: "Note",
            totpSecret: "JBSWY3DPEHPK3PXP",
            customFields: [CustomField(name: "PIN", value: "1234", isSecret: true)],
            tags: ["work"],
            favorite: false
        )

        var edited = base
        edited.title = "Updated"
        #expect(EditorDirtyState.hasUnsavedChanges(original: base, current: edited))

        edited = base
        edited.urls.append("https://app.example.com")
        #expect(EditorDirtyState.hasUnsavedChanges(original: base, current: edited))

        edited = base
        edited.username = "other@example.com"
        #expect(EditorDirtyState.hasUnsavedChanges(original: base, current: edited))

        edited = base
        edited.password = "new-secret"
        #expect(EditorDirtyState.hasUnsavedChanges(original: base, current: edited))

        edited = base
        edited.notes = "Changed note"
        #expect(EditorDirtyState.hasUnsavedChanges(original: base, current: edited))

        edited = base
        edited.totpSecret = ""
        #expect(EditorDirtyState.hasUnsavedChanges(original: base, current: edited))

        edited = base
        edited.customFields = []
        #expect(EditorDirtyState.hasUnsavedChanges(original: base, current: edited))

        edited = base
        edited.tags = ["personal"]
        #expect(EditorDirtyState.hasUnsavedChanges(original: base, current: edited))

        edited = base
        edited.favorite = true
        #expect(EditorDirtyState.hasUnsavedChanges(original: base, current: edited))

        edited.favorite = false
        #expect(!EditorDirtyState.hasUnsavedChanges(original: base, current: edited))
    }

    @Test func clearsPendingImportOnlyOnUnlockedToLockedTransition() {
        #expect(!EditorDirtyState.shouldClearPendingImportOnLock(wasUnlocked: false, isLocked: false))
        #expect(!EditorDirtyState.shouldClearPendingImportOnLock(wasUnlocked: false, isLocked: true))
        #expect(!EditorDirtyState.shouldClearPendingImportOnLock(wasUnlocked: true, isLocked: false))
        #expect(EditorDirtyState.shouldClearPendingImportOnLock(wasUnlocked: true, isLocked: true))
    }
}
