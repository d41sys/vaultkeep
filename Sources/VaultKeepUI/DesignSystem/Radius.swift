import CoreGraphics

/// Corner radius scale with concentric inner-radius calculation (HIG Materials / WWDC25-356).
enum VKRadius {
    static let xs: CGFloat = 6
    static let sm: CGFloat = 8
    static let row: CGFloat = 10
    static let md: CGFloat = 12
    static let lg: CGFloat = 18
    static let xl: CGFloat = 24

    static func concentric(outer: CGFloat, inset: CGFloat, minimum: CGFloat = xs) -> CGFloat {
        max(minimum, outer - inset)
    }
}
