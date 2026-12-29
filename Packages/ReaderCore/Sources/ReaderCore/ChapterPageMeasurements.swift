/// Measurements for one open book. Keep two earlier layouts for rotation, split
/// view and font changes. Only counts are retained, never chapter text or views.
public struct ChapterPageMeasurements<Layout: Equatable & Sendable>: Sendable {
    private var previous: [(layout: Layout, pages: [Int: Int])] = []
    private var pages: [Int: Int] = [:]
    public private(set) var layout: Layout?
    public private(set) var estimate: ChapterPageEstimate?

    public init() {}

    @discardableResult
    public mutating func select(_ next: Layout) -> Bool {
        guard next != layout else { return false }
        if let layout, !pages.isEmpty { previous.append((layout, pages)) }
        if let index = previous.firstIndex(where: { $0.layout == next }) {
            pages = previous.remove(at: index).pages
        } else {
            pages = [:]
        }
        if previous.count > 2 { previous.removeFirst() }
        layout = next
        estimate = nil
        return true
    }

    public func count(in chapter: Int) -> Int? { pages[chapter] }

    /// Reuse the current prefix table when a turn or search only changes the visible page.
    @discardableResult
    public mutating func record(chapter: Int, count: Int, sizes: [UInt64]) -> ChapterPageEstimate? {
        guard sizes.indices.contains(chapter), count > 0 else { return estimate }
        if let estimate, pages[chapter] == count { return estimate }
        pages[chapter] = count
        estimate = ChapterPageEstimate(chapterSizes: sizes, measuredPages: pages)
        return estimate
    }

    public mutating func discardInactiveLayouts() { previous.removeAll() }
}
