import Foundation

/// Numbers the pages of a whole book from the chapters measured so far. Other chapters are sized
/// by their share of the text, so the totals settle as more chapters are opened.
public struct ChapterPageEstimate: Equatable, Sendable {
    private static let maximumChapterPages = 1_000_000
    private let starts: [Int]
    public let isComplete: Bool
    public let hasPageSample: Bool
    public let chapterFractions: [Double]

    public var pageCount: Int { starts[starts.count - 1] }

    public init?(chapterSizes: [UInt64], measuredPages: [Int: Int]) {
        var measuredBytes = 0.0
        var measuredCount = 0
        var measuredChapters = 0
        var sampleBytes = 0.0
        var samplePages = 0
        for (chapter, pages) in measuredPages where chapterSizes.indices.contains(chapter) && pages > 0 {
            measuredBytes += Double(chapterSizes[chapter])
            let count = min(pages, Self.maximumChapterPages)
            measuredCount += count
            measuredChapters += 1
            if count > 1 {
                sampleBytes += Double(chapterSizes[chapter])
                samplePages += count
            }
        }
        guard measuredCount > 0 else { return nil }
        isComplete = measuredChapters == chapterSizes.count
        hasPageSample = isComplete || samplePages > 0
        // A cover or a short title leaf rarely fills the screen. Including one in the
        // density of full pages can wildly inflate the projected length of the book.
        let bytesPerPage = max(1, samplePages > 0
            ? sampleBytes / Double(samplePages) : measuredBytes / Double(measuredCount))
        var starts = [0]
        starts.reserveCapacity(chapterSizes.count + 1)
        for (chapter, size) in chapterSizes.enumerated() {
            let pages: Int
            if let measured = measuredPages[chapter], measured > 0 {
                pages = min(measured, Self.maximumChapterPages)
            } else {
                pages = Int(min(max(1, (Double(size) / bytesPerPage).rounded()), Double(Self.maximumChapterPages)))
            }
            starts.append(starts[chapter] + pages)
        }
        self.starts = starts
        let lastPage = Double(max(1, starts[chapterSizes.count] - 1))
        chapterFractions = starts.dropLast().map { Double($0) / lastPage }
    }

    public func location(at fraction: Double) -> (chapter: Int, progress: Double) {
        location(ofPage: ReaderPageReadout.index(at: fraction, count: pageCount))
    }

    public func pageIndex(chapter: Int, localPage: Int) -> Int? {
        guard chapter >= 0, chapter < starts.count - 1 else { return nil }
        return starts[chapter] + min(max(0, localPage), pages(in: chapter) - 1)
    }

    public func pageIndex(chapter: Int, progress: Double) -> Int? {
        guard chapter >= 0, chapter < starts.count - 1 else { return nil }
        return pageIndex(chapter: chapter, localPage: ReaderPageReadout.index(at: progress, count: pages(in: chapter)))
    }

    public func location(ofPage page: Int) -> (chapter: Int, progress: Double) {
        let page = min(max(0, page), pageCount - 1)
        var low = 0
        var high = starts.count - 2
        while low < high {
            let middle = (low + high + 1) / 2
            if starts[middle] <= page { low = middle } else { high = middle - 1 }
        }
        let last = pages(in: low) - 1
        return (low, last > 0 ? Double(page - starts[low]) / Double(last) : 0)
    }

    private func pages(in chapter: Int) -> Int { starts[chapter + 1] - starts[chapter] }
}
