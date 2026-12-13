import CoreGraphics

/// Window, column, and modal dimension tokens.
enum VKLayout {
    static let windowDefaultWidth: CGFloat = 1060
    static let windowDefaultHeight: CGFloat = 680
    static let windowMinWidth: CGFloat = 860
    static let windowMinHeight: CGFloat = 560

    static let sidebarMin: CGFloat = 195
    static let sidebarIdeal: CGFloat = 215
    static let sidebarMax: CGFloat = 260

    static let listMin: CGFloat = 240
    static let listIdeal: CGFloat = 270
    static let listMax: CGFloat = 320

    static let detailMaxWidth: CGFloat = 680
    static let workspaceMaxWidth: CGFloat = 760
    static let onboardingCardWidth: CGFloat = 420
    static let createVaultCardWidth: CGFloat = 460
    static let lockCardWidth: CGFloat = 390

    static let settingsWidth: CGFloat = 520
    static let menuBarWidth: CGFloat = 372
    static let menuBarScrollHeight: CGFloat = 320

    static let editorMinWidth: CGFloat = 520
    static let editorIdealWidth: CGFloat = 560
    static let editorMinHeight: CGFloat = 620
    static let editorIdealHeight: CGFloat = 680

    static let pairingSheetMinWidth: CGFloat = 480
    static let pairingSheetMinHeight: CGFloat = 580
    static let pairingQRSize: CGFloat = 220
    static let deviceBadgeSize: CGFloat = 44
    static let statusDotSize: CGFloat = 8
    static let emptyStateIconSize: CGFloat = 32
    static let emptyStateMaxWidth: CGFloat = 420

    static let macControlHitArea: CGFloat = 28
    #if os(iOS)
    static let controlHitArea: CGFloat = 44
    #else
    static let controlHitArea: CGFloat = macControlHitArea
    #endif
}
