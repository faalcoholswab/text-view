import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

public struct TextScrollLineCache<Layout: Equatable> {
    private var last: (layout: Layout, rect: CGRect, character: Int)?

    public init() {}

    public mutating func character(
        at y: CGFloat, layout: Layout, resolving: () -> (rect: CGRect, character: Int)?
    ) -> Int {
        if let last, last.layout == layout, last.rect.minY < y, y < last.rect.maxY {
            return last.character
        }
        guard let line = resolving() else {
            last = nil
            return 0
        }
        // In a paragraph gap TextKit can return a nearby line rather than one containing the probe.
        last = line.rect.minY < y && y < line.rect.maxY ? (layout, line.rect, line.character) : nil
        return line.character
    }
}
