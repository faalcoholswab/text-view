#if canImport(SwiftUI)
import SwiftUI

public enum ReadingColor {
    public static let text: Color = .primary
    public static let muted: Color = .secondary
    public static let accent: Color = .accentColor
    public static let panel = Color.primary.opacity(0.05)
}

public enum ReadingTypography {
    public static let heading: Font = .title3.weight(.semibold)
    public static let body: Font = .body
    public static let label: Font = .subheadline
    public static let symbol: Font = .title2.weight(.medium)
    public static let chromeIcon: Font = .body.weight(.medium)
    public static let statusFooter: Font = .caption2.weight(.medium)
}

public enum ReadingSpacing {
    public static let tight: CGFloat = 4
    public static let compact: CGFloat = 8
    public static let item: CGFloat = 12
    public static let gutter: CGFloat = 20
    public static let section: CGFloat = 32
    public static let minTouchTarget: CGFloat = 44
}
#endif
