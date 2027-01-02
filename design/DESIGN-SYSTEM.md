# VaultKeep Design System

Design tokens and rules for VaultKeep (macOS 15+ and iOS 18+).
Every view in `Sources/VaultKeepUI` consumes tokens from `Sources/VaultKeepUI/DesignSystem/` — never raw colors, corner radii, or animation durations.

The Mac app follows a launcher: one window, one search field that keeps the keyboard, one-line rows, and a bar along the bottom that says what Return does. The iPhone and iPad app keeps native tabs, lists and forms.

## Token Files

| File | Purpose |
|---|---|
| `Theme.swift` | `VKAccent` (default `system`, plus 7 curated accents), `VKThemeStore`, `.vkThemed(_:)`, `VKPalette`, and 4-state `Color.vkDynamic(...)` |
| `Grid.swift` | `VKSpace` on a 4 pt grid: `xxs` (4), `xs` (8), `sm` (12), `md` (16), `lg` (20), `xl` (24), `xxl` (32), plus `hair` (2) between a line and its subtitle and `inset` (6) from a control to the edge of what holds it |
| `Surfaces.swift` | `VKSurface` adaptive 4-state fills: `window`, `card`, `subtle`, `hover`, `hairline`, `shadow`, `warningFill`, `warningBorder`; `VKTextColor` for status words: `success`, `caution`, `warning`, `danger`; and `VKCharacterColor` for the digits and signs of a secret shown large |
| `Radius.swift` | `VKRadius` scale (`keyCap` 4, `xs` 6, `sm` 8, `field` 10, `md` 12, `lg` 18, `xl` 22) |
| `Layout.swift` | `VKLayout` window, row, field, sheet and hit-area dimensions (`rowHeight` 36, `metadataRowHeight` 40, `headerHeight` 52, `macControlHitArea` 28) |
| `Motion.swift` | `VKMotion` (`hover`, `quick`, `ui`, `numberRoll`) honoring `@Environment(\.accessibilityReduceMotion)` |

## Components

| File | Purpose |
|---|---|
| `WindowChrome.swift` | Mac: `.vkWindowChrome()` (one frosted surface under a hidden title bar), `.vkBelowHeader()` for everything that scrolls, `VKHeader`, `VKPageHeader` (back button, Esc). In full screen the window has no toolbar and the header starts at the edge. The app ignores the system's saved windows and never opens in full screen, where the title bar would stay over the header |
| `SelectableRows.swift` | Mac: `VKSelectableRows`, `VKSelectableList` (with `isPage` as wide as the other pages), `.vkMovesSelection` (arrow keys while a text field has the keyboard) |
| `VKAction.swift` | `VKAction`: one value that feeds the action bar, the action panel and the context menu |
| `ActionBar.swift` | Mac: `VKActionBar` along the bottom of every page and custom sheet |
| `Status.swift` | `VKStatus`: “Copied password”, with `isFailure` “Could not copy”, and with an undo “Moved to Recently Deleted” beside an Undo button. Mac: `VKStatusSwitcher` in the action bar. iPhone and iPad: `.vkStatusBanner` at the bottom |
| `ActionPanel.swift` | Mac: `VKActionPanel`, every action for the selected item, opened with `⌘K` |
| `KeyCaps.swift` | `KeyCaps`: a shortcut drawn as one cap per key, also one the user chose |
| `MetadataRow.swift` | `VKMetadataRow`, `VKRowDivider`: on the Mac a column of labels, a column of values, and the buttons at the trailing edge; `VKPageScroll` for every page that scrolls; `.vkPageWidth()` keeps a page of them readable in a wide window |
| `Field.swift` | `.vkField("Name")`: filled text field, with an optional button inside its trailing edge; VoiceOver says the name, and it scrolls into view when it gets the keyboard |
| `Buttons.swift` | `.vkPrimary`, `.vkSecondary`, `VKButtonRow` (side by side, or stacked where the words do not fit), `VKBarButtonStyle`, `VKTextButtonStyle` (words at the end of a heading), `VKIconButton`, `VKIconMenu` (the same button with a menu), `RevealButton` |
| `Components.swift` | `VKMessage` (empty states), `VKNotice`, `VKProgressLine`, `VKTitleRow` (a picture beside a name of any length: the picture does not move when the name takes a second line), `MonogramAvatar` (the first letter of a login, the symbol of a secure note or a card), `VaultShieldEmblem`, `TagPill`, `ExperimentalPill`, `CopyFeedbackButton`, `.vkCard()`, `.vkHoverFill()`, `.vkFooter()` (on the content of every form footer in `VaultKeepUI`, which otherwise looks different from one macOS SDK to the next) |

## Rules

1. **One Window, No Sidebar (Mac):** The root is the search. Paste & Parse, Generated Passwords, Password Check, Double Logins, Devices & Sync and Recently Deleted are tools: they are listed below the items, open as a page over the whole window, and Esc goes back. Settings, and sheets that are a plain form, stay native (`Settings` `TabView`, `.formStyle(.grouped)`).
2. **Adaptive Color & Accent:** Default accent is `system` (follows macOS System Settings). Custom colors declare 4 states (Light, Dark, High-Contrast Light, High-Contrast Dark) via `Color.vkDynamic`. Accent-colored text uses `accent.accentTextColor`; glyphs on accent fills use `accent.onAccentColor` (never fixed white). Status words use `VKTextColor`, because the system green, orange, yellow and red are too light to read on a light window; symbols keep the system colors. Light and Dark mode always follow the system.
3. **Typography:** Use macOS system text styles (Body 13 pt, Headline bold 13 pt, Callout 12 pt, Caption 10 pt minimum). Monospace only for passwords, TOTP codes, browser connect codes, client IDs, extension IDs and code in a note. Headings in a note stay below the title of the item: Title 3, then Headline. Use `.contentTransition(.numericText())` on live numbers (TOTP code and countdown).
4. **Equal Gaps:** A box inside another is equally far from every edge it is near. In bars, rows and panels that distance is `VKSpace.inset`; a smaller box centered in a row takes the same gap at the end of the row.
   **Shared Edges:** What stands in a column shares one edge, whatever is beside it: the values of a page start at one, as do the headings of a form and the text of its rows, and the accounts of the main list end at one. In the menu bar they follow the title instead, so that the copy buttons of the row under the pointer do not move them. A line under a label starts where the label's words do, not under its symbol. Form headings are plain text, because symbols of different widths would move the words. A page scrolls in a `VKPageScroll`, so that a scroll bar cannot push it out of line with the header and the fields around it.
5. **Concentric Corners:** Outer radius = inner radius + gap: 6 pt icons in 12 pt rows in an 18 pt panel, 10 pt fields in a 22 pt card. One primary button per screen, or per card where each card is its own decision.
6. **Few Borders:** Separate with space, a quiet fill, or one line. Only a floating panel and a card of fields have an outline. The search field never gets a ring; other fields do while edited.
7. **Hover & Selection:** One highlight slides to the row under the pointer. The selected row keeps only its text weight meanwhile, and gets the highlight back when the pointer leaves. Rows selected together each keep a fill of their own under it, and those that touch share one shape. Hover never moves the selection or lowers contrast.
8. **Motion:** Route every animation through `VKMotion`. Buttons that stand alone sink when pressed; rows, menus and disclosures do not. Never animate search filtering or initial layout.
9. **Keyboard:** Everything works without the mouse. A screen that asks for one thing has the keyboard in that field as soon as it appears (`.focusedOnAppear`). Every action on an item has a shortcut, shown as key caps where the action is offered; tools open from the search with Return. A bare Return is never a menu bar shortcut, because it would swallow every Return typed in the window. A button whose action depends on what is chosen gets its key from `.vkShortcut(_:for:)`, never from `.keyboardShortcut`, which would go on acting on the first choice; `VKActionBar` takes care of it itself.
10. **Menu Bar:** Every action on an item also lives in `.commands`. While an editor or the pairing sheet is open, nothing in the menu bar may close or replace it. The Item menu sends a `LoginCommand` to the main window and keeps the same commands for every item, under names that fit all kinds. The action bar, the action panel and the context menu name the command for the selected item: Copy Number, not Copy Password, on a card.
11. **Accessibility:** Every icon-only button has a title, a `.help("Verb phrase (Shortcut)")` and at least a `28 × 28 pt` hit area on macOS (`44 × 44 pt` on iOS); `VKIconButton` does this. The placeholder of a text field is not its name for VoiceOver: `.vkField("Name")` gives it one, a field outside a form needs `.accessibilityLabel`. The header of a form section that is not a plain `Text` needs `.accessibilityAddTraits(.isHeader)`.
12. **Lasting Warnings:** A problem that stays true (unsaved changes, lost changes) is a `VKNotice` with one action, shown until it is resolved or dismissed, never an alert. An offer the user can turn down has a second button for that; the two stack where they do not fit. Ask with an alert only before the user does something that loses data. What can be taken back is done without asking, and the status says so with Undo: deleting moves to Recently Deleted, so only Delete Now and Empty there ask. A wrong master password is said next to its field.
13. **Kinds of Item:** The symbol and the subtitle of a row tell the kind: the user name of a login, “Secure Note”, or the brand and last four digits of a card. The text of a note is never in a list, because it may be a recovery phrase: a note without a title is called “Secure Note”, and the number, security code and PIN of a card are hidden until revealed, as passwords are. Brands are written, never drawn. A passport or a server is no kind of its own but a secure note or a login with the fields of a template; in the editor, the fields of a note without text come before the text.
14. **MenuBarExtra Popover:** Never use an unbounded `ScrollView.frame(maxHeight:)` inside `MenuBarExtra(.window)` — render `≤ 6` rows in a direct `VStack` and `> 6` in a `ScrollView` with explicit `.frame(height: VKLayout.menuBarScrollHeight)`.

## Shortcuts (Mac)

| Keys | Action |
|---|---|
| `↑` `↓` | Move through the list |
| `⇧↑` `⇧↓`, `⇧` click | Select from there to here |
| `⌘` click | Add an item to what is selected, or take it out |
| `⌘A` | Select every item in the list; with text in the search, that text first |
| `↵` | Copy Password, Number (card) or Text (secure note), or open the selected tool. In Recently Deleted: Put Back |
| `⌘↵` | Copy Username, or Name on Card |
| `⌥⌘C` | Copy One-Time Code, or Security Code (card) |
| `⌥⌘E` | Copy Expiry Date (card) |
| `⌥⌘P` | Copy PIN (card) |
| `⌥⌘L` | Show Password or Number in Large Letters |
| `⌘O` | Open Website |
| `⌥⌘O` | Change Password on Website |
| `⌘E` | Edit Item |
| `⇧⌘F` | Add to or Remove from Favorites |
| `⌃⌘A` | Archive or Unarchive |
| `⌃X` | Delete Item, or Delete Now in Recently Deleted |
| `⌘Z` | Undo the delete, the change of the archive or a change to several items, while the status offers it |
| `⇧⌘⌫` | Empty Recently Deleted, on its page |
| `⌘K` | Show Actions |
| `⌘N` | New Login |
| `⇧⌘N` | New Secure Note |
| `⌥⌘N` | New Card |
| `⌘F` | Find Items |
| `⇧⌘P` | Paste & Parse |
| `⌃⌘L` | Lock Vault |
| `⌘R` | In Password Check: look for exposed passwords |
| `⌘.` | In Password Check: cancel the check |
| `⌘,` | Settings |
| `esc` | Let go of several selected items, clear the search, close the panel, or go back |
