import Foundation
import Testing
@testable import VaultCore

@Suite struct CompanionUnlockPolicyTests {
    @Test func quickUnlockModeCodableRoundTrip() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        for mode in QuickUnlockMode.allCases {
            let encoded = try encoder.encode(mode)
            let decoded = try decoder.decode(QuickUnlockMode.self, from: encoded)
            #expect(decoded == mode)
            #expect(QuickUnlockMode(rawValue: mode.rawValue) == mode)
        }
        #expect(QuickUnlockMode.allCases == [.disabled, .biometryOnly, .companionOnly, .biometryOrCompanion])
    }

    @Test func quickUnlockModeFactorFlags() {
        #expect(!QuickUnlockMode.disabled.isEnabled)
        #expect(!QuickUnlockMode.disabled.usesBiometry)
        #expect(!QuickUnlockMode.disabled.usesCompanion)

        #expect(QuickUnlockMode.biometryOnly.isEnabled)
        #expect(QuickUnlockMode.biometryOnly.usesBiometry)
        #expect(!QuickUnlockMode.biometryOnly.usesCompanion)

        #expect(QuickUnlockMode.companionOnly.isEnabled)
        #expect(!QuickUnlockMode.companionOnly.usesBiometry)
        #expect(QuickUnlockMode.companionOnly.usesCompanion)

        #expect(QuickUnlockMode.biometryOrCompanion.isEnabled)
        #expect(QuickUnlockMode.biometryOrCompanion.usesBiometry)
        #expect(QuickUnlockMode.biometryOrCompanion.usesCompanion)
    }

    @Test func missingEntitlementAlwaysDegradesToDisabled() {
        let unentitledMatrix = [
            UnlockHardwareCapabilities(hasBiometry: false, hasCompanion: false, hasKeychainEntitlement: false),
            UnlockHardwareCapabilities(hasBiometry: true, hasCompanion: false, hasKeychainEntitlement: false),
            UnlockHardwareCapabilities(hasBiometry: false, hasCompanion: true, hasKeychainEntitlement: false),
            UnlockHardwareCapabilities(hasBiometry: true, hasCompanion: true, hasKeychainEntitlement: false),
        ]

        for capabilities in unentitledMatrix {
            #expect(!capabilities.canUseAnyQuickUnlock)
            #expect(UnlockMethodPolicy.availableModes(for: capabilities) == [.disabled])
            for requested in QuickUnlockMode.allCases {
                #expect(UnlockMethodPolicy.effectiveMode(requested: requested, capabilities: capabilities) == .disabled)
            }
        }
    }

    @Test func effectiveModeWithNoHardwareDegradesToDisabled() {
        let capabilities = UnlockHardwareCapabilities(
            hasBiometry: false,
            hasCompanion: false,
            hasKeychainEntitlement: true
        )
        #expect(!capabilities.hasAnyQuickUnlockHardware)
        #expect(!capabilities.canUseAnyQuickUnlock)
        for requested in QuickUnlockMode.allCases {
            #expect(UnlockMethodPolicy.effectiveMode(requested: requested, capabilities: capabilities) == .disabled)
        }
    }

    @Test func effectiveModeBiometryOnlyHardware() {
        let capabilities = UnlockHardwareCapabilities(
            hasBiometry: true,
            hasCompanion: false,
            hasKeychainEntitlement: true
        )
        #expect(capabilities.hasAnyQuickUnlockHardware)
        #expect(capabilities.canUseAnyQuickUnlock)
        #expect(UnlockMethodPolicy.effectiveMode(requested: .disabled, capabilities: capabilities) == .disabled)
        #expect(UnlockMethodPolicy.effectiveMode(requested: .biometryOnly, capabilities: capabilities) == .biometryOnly)
        #expect(UnlockMethodPolicy.effectiveMode(requested: .companionOnly, capabilities: capabilities) == .disabled)
        #expect(UnlockMethodPolicy.effectiveMode(requested: .biometryOrCompanion, capabilities: capabilities) == .biometryOnly)
    }

    @Test func effectiveModeCompanionOnlyDesktopMacHardware() {
        let capabilities = UnlockHardwareCapabilities(
            hasBiometry: false,
            hasCompanion: true,
            hasKeychainEntitlement: true
        )
        #expect(capabilities.hasAnyQuickUnlockHardware)
        #expect(capabilities.canUseAnyQuickUnlock)
        #expect(UnlockMethodPolicy.effectiveMode(requested: .disabled, capabilities: capabilities) == .disabled)
        #expect(UnlockMethodPolicy.effectiveMode(requested: .biometryOnly, capabilities: capabilities) == .disabled)
        #expect(UnlockMethodPolicy.effectiveMode(requested: .companionOnly, capabilities: capabilities) == .companionOnly)
        #expect(UnlockMethodPolicy.effectiveMode(requested: .biometryOrCompanion, capabilities: capabilities) == .companionOnly)
    }

    @Test func effectiveModeBiometryAndCompanionHardware() {
        let capabilities = UnlockHardwareCapabilities(
            hasBiometry: true,
            hasCompanion: true,
            hasKeychainEntitlement: true
        )
        for requested in QuickUnlockMode.allCases {
            #expect(UnlockMethodPolicy.effectiveMode(requested: requested, capabilities: capabilities) == requested)
        }
    }

    @Test func availableModesCoversAllHardwareCombinations() {
        let none = UnlockHardwareCapabilities(hasBiometry: false, hasCompanion: false, hasKeychainEntitlement: true)
        #expect(UnlockMethodPolicy.availableModes(for: none) == [.disabled])

        let biometryOnly = UnlockHardwareCapabilities(hasBiometry: true, hasCompanion: false, hasKeychainEntitlement: true)
        #expect(UnlockMethodPolicy.availableModes(for: biometryOnly) == [.disabled, .biometryOnly])

        let companionOnly = UnlockHardwareCapabilities(hasBiometry: false, hasCompanion: true, hasKeychainEntitlement: true)
        #expect(UnlockMethodPolicy.availableModes(for: companionOnly) == [.disabled, .companionOnly])

        let both = UnlockHardwareCapabilities(hasBiometry: true, hasCompanion: true, hasKeychainEntitlement: true)
        #expect(UnlockMethodPolicy.availableModes(for: both) == [.disabled, .biometryOnly, .companionOnly, .biometryOrCompanion])

        for hasBiometry in [false, true] {
            for hasCompanion in [false, true] {
                for hasEntitlement in [false, true] {
                    let cap = UnlockHardwareCapabilities(
                        hasBiometry: hasBiometry,
                        hasCompanion: hasCompanion,
                        hasKeychainEntitlement: hasEntitlement
                    )
                    for mode in UnlockMethodPolicy.availableModes(for: cap) {
                        #expect(UnlockMethodPolicy.effectiveMode(requested: mode, capabilities: cap) == mode)
                    }
                }
            }
        }
    }

    @Test func reconcileHandlesLegacyUpgradeMissingKeyAndPersistedModes() {
        // Legacy upgrade: Keychain key exists from before mode preference was stored.
        #expect(UnlockMethodPolicy.reconcile(persisted: nil, hasStoredKey: true) == .biometryOnly)

        // Missing key: always disabled regardless of persisted preference.
        #expect(UnlockMethodPolicy.reconcile(persisted: nil, hasStoredKey: false) == .disabled)
        for mode in QuickUnlockMode.allCases {
            #expect(UnlockMethodPolicy.reconcile(persisted: mode, hasStoredKey: false) == .disabled)
        }

        // Key present with persisted preference: preserve persisted mode.
        for mode in QuickUnlockMode.allCases {
            #expect(UnlockMethodPolicy.reconcile(persisted: mode, hasStoredKey: true) == mode)
        }
    }
}
