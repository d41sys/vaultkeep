import CoreGraphics

/// Window, column, and modal dimension tokens.
public enum VKLayout {
    public static let windowDefaultWidth: CGFloat = 1060
    public static let windowDefaultHeight: CGFloat = 680
    public static let windowMinWidth: CGFloat = 860
    public static let windowMinHeight: CGFloat = 560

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
    static let joinVaultMaxWidth: CGFloat = 520
    static let lockCardWidth: CGFloat = 390
    static let browserRequestWidth: CGFloat = 460
    static let chatBubbleGutter: CGFloat = 48
    static let qrCodeSize: CGFloat = 220

    static let settingsWidth: CGFloat = 520
    static let settingsBrowserHeight: CGFloat = 420
    static let menuBarWidth: CGFloat = 372
    static let menuBarScrollHeight: CGFloat = 320

    static let editorMinWidth: CGFloat = 520
    static let editorIdealWidth: CGFloat = 560
    static let editorMinHeight: CGFloat = 620
    static let editorIdealHeight: CGFloat = 680

    static let generatorMinWidth: CGFloat = 460
    static let generatorMinHeight: CGFloat = 500
    static let pairingMinWidth: CGFloat = 480
    static let pairingMinHeight: CGFloat = 580
    static let importReviewMinWidth: CGFloat = 520
    static let importReviewMinHeight: CGFloat = 560

    static let macControlHitArea: CGFloat = 28

    #if os(macOS)
    public static let controlHitArea: CGFloat = 28
    #else
    public static let controlHitArea: CGFloat = 44
    #endif
}
