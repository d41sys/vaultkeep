# VaultKeep Design System

Design tokens and Apple HIG rules for VaultKeep (macOS 15+ and iOS 18+).
Every view in `Sources/VaultKeepUI` consumes tokens from `Sources/VaultKeepUI/DesignSystem/` — never raw colors, corner radii, or animation durations.

## Token Files

| File | Purpose |
|---|---|
| `Theme.swift` | `VKAccent` (default `system`, plus 7 curated accents), `VKThemeStore`, `.vkThemed(_:)`, `VKPalette`, and 4-state `Color.vkDynamic(...)` |
| `Grid.swift` | `VKSpace` strict 4 pt grid: `xxs` (4), `xs` (8), `sm` (12), `md` (16), `lg` (20), `xl` (24), `xxl` (32) |
| `Surfaces.swift` | `VKSurface` adaptive 4-state translucent fills: `card`, `subtle`, `hover`, `hairline`, `warningFill`, `warningBorder`, `successFill` |
| `Radius.swift` | `VKRadius` scale (`xs` 6, `sm` 8, `row` 10, `md` 12, `lg` 18, `xl` 24) and `concentric(outer:inset:)` |
| `Layout.swift` | `VKLayout` window, column, sheet, settings, and hit-area dimensions (`macControlHitArea` 28 pt) |
| `Motion.swift` | `VKMotion` (`hover`, `quick`, `ui`, `numberRoll`) honoring `@Environment(\.accessibilityReduceMotion)` |
| `Components.swift` | `.vkCard()`, `.vkWarningSurface()`, `VKNotice`, `.vkHoverFill()`, `MonogramAvatar`, `VaultShieldEmblem`, `VKSectionHeader`, `TagPill`, `ExperimentalPill`, `CopyFeedbackButton`, `CopyActionPill` |

## Rules

1. **System First (Apple HIG):** Use native `NavigationSplitView`, `.listStyle(.sidebar)`, `Settings` `TabView` with `.formStyle(.grouped)`, `.toolbar`, `.contextMenu`, and standard SF Symbols (`document.on.document`, `plus`, `lock`, `star`, `pencil`, `trash`).
2. **Adaptive Color & Accent:** Default accent is `system` (follows macOS System Settings). Custom colors declare 4 states (Light, Dark, High-Contrast Light, High-Contrast Dark) via `Color.vkDynamic`. Accent-colored text uses `accent.accentTextColor`; glyphs on accent fills use `accent.onAccentColor` (never fixed white). Light and Dark mode always follow the system.
3. **Typography:** Use macOS system text styles (Body 13 pt, Headline bold 13 pt, Callout 12 pt, Caption 10 pt minimum). Monospace only for passwords, TOTP codes, browser connect codes, client IDs and extension IDs. Use `.contentTransition(.numericText())` on live numbers (TOTP code and countdown).
4. **Spacing & Concentricity:** Align all gaps and padding to `VKSpace`. Inner corners follow `VKRadius.concentric(outer:inset:)`. One primary button per screen or card.
5. **Motion & Responsiveness:** Route every animation through `VKMotion`. Never animate search filtering or initial layout. Hover states use `.vkHoverFill()` and never lower contrast or move selection.
6. **Keyboard & Menu Bar:** Every toolbar and primary action lives in `.commands` with its standard shortcut (`⌘N` New Login, `⌘F` Find, `⌘E` Edit, `⇧⌘P` Paste & Parse, `⌃⌘L` Lock Vault, `⌃⌘S` Sidebar, `⌘,` Settings).
7. **Accessibility:** Every icon-only button uses `Button("Title", systemImage:)` + `.labelStyle(.iconOnly)` + `.help("Verb phrase (Shortcut)")` and at least `28 × 28 pt` hit area on macOS (`44 × 44 pt` on iOS).
8. **Lasting Warnings:** A problem that stays true (unsaved changes, lost changes) is a `VKNotice` with one action, shown until it is resolved or dismissed, never an alert. Ask with an alert only before the user does something that loses data.
9. **MenuBarExtra Popover:** Never use an unbounded `ScrollView.frame(maxHeight:)` inside `MenuBarExtra(.window)` — render `≤ 6` rows in a direct `VStack` and `> 6` in a `ScrollView` with explicit `.frame(height: VKLayout.menuBarScrollHeight)`.
