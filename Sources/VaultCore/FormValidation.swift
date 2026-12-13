import Foundation

/// Validation rules for creating a new vault master password.
public enum MasterPasswordPolicy {
    public enum ValidationError: Equatable, Sendable {
        case tooShort
        case whitespaceOnly
        case mismatch
    }

    public static let minimumLength = 8

    /// Validates a new master password and its confirmation without trimming the password itself.
    /// Multi-word passphrases containing spaces are valid; whitespace-only strings are rejected.
    public static func validate(password: String, confirmation: String) -> ValidationError? {
        if password.count < minimumLength {
            return .tooShort
        }
        if password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .whitespaceOnly
        }
        if password != confirmation {
            return .mismatch
        }
        return nil
    }
}

/// Pure state checks for editor dirty-tracking and lock-time hygiene.
public enum EditorDirtyState {
    public static func hasUnsavedChanges(original: CredentialDraft, current: CredentialDraft) -> Bool {
        current != original
    }

    /// Returns `true` only on an unlocked-to-locked transition so imports that arrive while the
    /// vault is already locked survive until unlock, whereas stale imports are cleared on lock.
    public static func shouldClearPendingImportOnLock(wasUnlocked: Bool, isLocked: Bool) -> Bool {
        wasUnlocked && isLocked
    }
}
