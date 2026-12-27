import CoreGraphics

/// Window, column, and modal dimension tokens.
enum VKLayout {
    /// The strip beside the window buttons; AppKit centers them in it.
    static let headerHeight: CGFloat = 52
    static let windowButtonsWidth: CGFloat = 92
    static let listWidth: CGFloat = 320
    static let rowHeight: CGFloat = 36
    static let rowIcon: CGFloat = 24
    /// The least of an account that is worth showing beside a login's title.
    static let rowAccountMinWidth: CGFloat = 48
    static let sectionTitleHeight: CGFloat = 28
    static let metadataRowHeight: CGFloat = 40
    #if os(macOS)
    static let fieldHeight: CGFloat = 36
    #else
    static let fieldHeight: CGFloat = 44
    #endif
    #if os(macOS)
    /// From the edge of a form's rows to their text. macOS insets a footer by itself unless the app was built with the
    /// macOS 27 SDK (Swift 6.4) and runs on that system or a later one.
    static let footerInset: CGFloat = {
        #if compiler(>=6.4)
        if #available(macOS 27, *) { return 10 }
        #endif
        return 0
    }()
    #endif
    static let formLabelWidth: CGFloat = 128
    static let keyCap: CGFloat = 20
    static let keyCapGap: CGFloat = 2
    static let actionPanelWidth: CGFloat = 330

    static let pageMaxWidth: CGFloat = 720
    static let signInWidth: CGFloat = 340
    static let onboardingWidth: CGFloat = 420

    static let settingsWidth: CGFloat = 520
    static let settingsListHeight: CGFloat = 440
    static let backupSheetWidth: CGFloat = 460
    static let backupSheetHeight: CGFloat = 440
    static let recoveryListHeight: CGFloat = 180
    static let passwordSheetWidth: CGFloat = 460
    static let promptWidth: CGFloat = 460
    static let menuBarWidth: CGFloat = 372
    static let menuBarScrollHeight: CGFloat = 264

    static let editorWidth: CGFloat = 580
    /// Low enough to stay inside a window of `MacWindowSize.initial`.
    static let editorHeight: CGFloat = 500

    static let macControlHitArea: CGFloat = 28
    #if os(macOS)
    static let iconButton = macControlHitArea
    #else
    static let iconButton: CGFloat = 44
    #endif
    /// `VKActionBar`: its line, and a control with the inset above and below.
    static let actionBarHeight: CGFloat = 1 + macControlHitArea + 2 * VKSpace.inset

    /// What puts something at the end of a list row as far from that end as from the row's top and bottom.
    static func rowEndPadding(for height: CGFloat) -> CGFloat { (rowHeight - height) / 2 - VKSpace.inset }
}
