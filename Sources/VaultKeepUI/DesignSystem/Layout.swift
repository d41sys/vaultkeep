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
    static let settingsListHeight: CGFloat = 440
    static let backupSheetWidth: CGFloat = 460
    static let backupSheetHeight: CGFloat = 440
    static let recoveryListHeight: CGFloat = 180
    static let passwordSheetWidth: CGFloat = 460
    static let promptWidth: CGFloat = 460
    static let menuBarWidth: CGFloat = 372
    static let menuBarScrollHeight: CGFloat = 320

    static let editorMinWidth: CGFloat = 520
    static let editorIdealWidth: CGFloat = 560
    static let editorMinHeight: CGFloat = 620
    static let editorIdealHeight: CGFloat = 680

    static let macControlHitArea: CGFloat = 28
}
