import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

public enum PDFPageEnd {
    public static func isVisible(lastPage: CGRect, viewport: CGRect) -> Bool {
        let visible = viewport.intersection(lastPage)
        return !visible.isNull && visible.width > 1 && visible.height > 1 && lastPage.maxY <= viewport.maxY
    }
}
