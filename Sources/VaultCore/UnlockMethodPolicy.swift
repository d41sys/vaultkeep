import Foundation

/// How the vault key is protected in the data-protection Keychain for quick unlock.
public enum QuickUnlockMode: String, Codable, CaseIterable, Equatable, Sendable {
    case disabled
    case biometryOnly
    case companionOnly
    case biometryOrCompanion

    public var isEnabled: Bool { self != .disabled }

    public var usesBiometry: Bool {
        self == .biometryOnly || self == .biometryOrCompanion
    }

    public var usesCompanion: Bool {
        self == .companionOnly || self == .biometryOrCompanion
    }
}

/// Snapshot of the hardware and build entitlements required for quick unlock.
public struct UnlockHardwareCapabilities: Equatable, Sendable {
    public var hasBiometry: Bool
    public var hasCompanion: Bool
    public var hasKeychainEntitlement: Bool

    public init(hasBiometry: Bool, hasCompanion: Bool, hasKeychainEntitlement: Bool) {
        self.hasBiometry = hasBiometry
        self.hasCompanion = hasCompanion
        self.hasKeychainEntitlement = hasKeychainEntitlement
    }

    public var hasAnyQuickUnlockHardware: Bool {
        hasBiometry || hasCompanion
    }

    public var canUseAnyQuickUnlock: Bool {
        hasKeychainEntitlement && hasAnyQuickUnlockHardware
    }
}

/// Pure, deterministic policy evaluator for quick unlock modes across macOS and iOS capabilities.
public enum UnlockMethodPolicy {
    /// Resolves `requested` against the device's actual hardware and process keychain entitlement.
    ///
    /// Forces `.disabled` whenever the process lacks a keychain entitlement, downgrades `.biometryOrCompanion`
    /// to whichever factor is available, and rejects unsupported single-factor modes as `.disabled`.
    public static func effectiveMode(
        requested: QuickUnlockMode,
        capabilities: UnlockHardwareCapabilities
    ) -> QuickUnlockMode {
        guard capabilities.hasKeychainEntitlement else { return .disabled }
        switch requested {
        case .disabled:
            return .disabled
        case .biometryOnly:
            return capabilities.hasBiometry ? .biometryOnly : .disabled
        case .companionOnly:
            return capabilities.hasCompanion ? .companionOnly : .disabled
        case .biometryOrCompanion:
            switch (capabilities.hasBiometry, capabilities.hasCompanion) {
            case (true, true): return .biometryOrCompanion
            case (true, false): return .biometryOnly
            case (false, true): return .companionOnly
            case (false, false): return .disabled
            }
        }
    }

    /// Reconciles a persisted `QuickUnlockMode` preference against whether a Keychain vault key actually exists.
    ///
    /// If no key is stored, quick unlock is `.disabled`. If a key exists from an older version before the mode
    /// preference was persisted (`persisted == nil`), defaults to `.biometryOnly`.
    public static func reconcile(persisted: QuickUnlockMode?, hasStoredKey: Bool) -> QuickUnlockMode {
        guard hasStoredKey else { return .disabled }
        return persisted ?? .biometryOnly
    }

    /// All quick unlock modes selectable for `capabilities`, always starting with `.disabled`.
    public static func availableModes(for capabilities: UnlockHardwareCapabilities) -> [QuickUnlockMode] {
        guard capabilities.hasKeychainEntitlement else { return [.disabled] }
        var modes: [QuickUnlockMode] = [.disabled]
        if capabilities.hasBiometry {
            modes.append(.biometryOnly)
        }
        if capabilities.hasCompanion {
            modes.append(.companionOnly)
        }
        if capabilities.hasBiometry && capabilities.hasCompanion {
            modes.append(.biometryOrCompanion)
        }
        return modes
    }
}
