import SwiftUI

/// Use the actual split-view width, including during Stage Manager resizing.
/// Fixed cell widths keep every series and the main shelf on the same columns.
struct ShelfGrid {
    let columns: [GridItem]
    let coverWidth: CGFloat

    init(in width: CGFloat, accessibility: Bool) {
        let spacing: CGFloat = 14
        let usable = width.isFinite ? max(0, width) : 0
        let minimum: CGFloat = accessibility ? 170 : 102
        let capacity = Int((usable + spacing) / (minimum + spacing))
        let comfortable = max(3, Int((usable + spacing) / 148))
        let count = max(1, min(capacity, comfortable))
        let item = (usable - CGFloat(count - 1) * spacing) / CGFloat(count)
        coverWidth = min(item, 220)
        columns = Array(repeating: GridItem(.fixed(coverWidth), spacing: spacing, alignment: .top), count: count)
    }
}
