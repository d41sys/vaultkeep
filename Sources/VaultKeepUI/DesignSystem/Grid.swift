import CoreGraphics

/// Spacing scale on a strict 4 pt grid (HIG Layout / mac-design rule 32).
enum VKSpace {
    /// Between a line of text and the smaller line that belongs to it.
    static let hair: CGFloat = 2
    /// From a control or highlight to the edge of the bar, row or panel that holds it. Off the grid so that the corners
    /// nest: 6 pt icon buttons in 12 pt rows in 18 pt panels.
    static let inset: CGFloat = 6
    static let xxs: CGFloat = 4
    static let xs: CGFloat = 8
    static let sm: CGFloat = 12
    static let md: CGFloat = 16
    static let lg: CGFloat = 20
    static let xl: CGFloat = 24
    static let xxl: CGFloat = 32
}
