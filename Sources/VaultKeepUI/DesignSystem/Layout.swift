import CoreGraphics

/// Window, column, and modal dimension tokens.
enum VKLayout {
    /// The strip beside the window buttons; AppKit centers them in it.
    static let headerHeight: CGFloat = 52
    static let windowButtonsWidth: CGFloat = 92
    static let listWidth: CGFloat = 320
    static let rowHeight: CGFloat = 36
    static let rowIcon: CGFloat = 24
    static let sectionTitleHeight: CGFloat = 28
    static let metadataRowHeight: CGFloat = 40
    #if os(macOS)
    static let fieldHeight: CGFloat = 36
    #else
    static let fieldHeight: CGFloat = 44
    #endif
    #if os(macOS)
    /// From the edge of a form's rows to their text. A Mac app built with the macOS 27 SDK (Swift 6.4) has to inset a
    /// footer by it, whatever system it runs on; built with an older one, the footer has it already.
    #if compiler(>=6.4)
    static let footerInset: CGFloat = 10
    #else
    static let footerInset: CGFloat = 0
    #endif
    #endif
    /// The column of labels beside the fields of the editor and the values of a page.
    static let labelWidth: CGFloat = 128
    /// From the middle of a line of body text down to its baseline.
    static let bodyBaseline: CGFloat = 4.5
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
    static let tagsWidth: CGFloat = 460
    /// Of two or three items side by side, and the least that one of them gets.
    static let comparisonWidth: CGFloat = 680
    static let comparisonHeight: CGFloat = 460
    static let comparisonColumn: CGFloat = 180
    static let tagsHeight: CGFloat = 400
    static let passwordSheetWidth: CGFloat = 460
    static let promptWidth: CGFloat = 460
    /// The box of one character of a secret shown large.
    static let largeCharacterWidth: CGFloat = 44
    static let largeCharacterHeight: CGFloat = 60
    static let sheetSize = CGSize(width: 760, height: 560)
    /// A page of the emergency sheet as it is shown before it is printed.
    static let printedPageWidth: CGFloat = 380
    /// The QR code of a network, with its white edge.
    static let wifiCode: CGFloat = 220
    static let wifiWidth: CGFloat = 340
    static let menuBarWidth: CGFloat = 372
    static let menuBarScrollHeight: CGFloat = 264

    /// The text of a secure note in the editor, while it is short.
    static let noteMinHeight: CGFloat = 160
    /// Three lines of the notes beside other values.
    static let notesMinHeight: CGFloat = 48

    static let editorWidth: CGFloat = 580
    /// Low enough to stay inside a window of `MacWindowSize.initial`.
    static let editorHeight: CGFloat = 500
    /// The longest address beside a login in Password Check.
    static let addressWidth: CGFloat = 240
    /// The menu that says where a code from Google Authenticator goes.
    static let codeTargetWidth: CGFloat = 220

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
