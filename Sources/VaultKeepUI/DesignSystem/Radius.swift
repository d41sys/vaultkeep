import CoreGraphics

/// Corner radius scale. Nested corners are concentric: outer radius = inner radius + gap (WWDC25-356).
enum VKRadius {
    static let keyCap: CGFloat = 4
    static let xs: CGFloat = 6
    static let sm: CGFloat = 8
    static let field: CGFloat = 10
    static let md: CGFloat = 12
    static let lg: CGFloat = 18
    static let xl: CGFloat = 22
}
