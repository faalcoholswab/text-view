import Foundation
import TextEngine
import UIKit

/// The pages of one loaded window, for both page views. An exact window (opened at a page of the
/// book's index for the same typesetting) uses the index's page ranges as they are. Any other
/// window is cut here, from its first character, with the same cutter and span rules as the
/// index (`TextStreamingPaginator.pageLength`); those pages are provisional, since the window
/// does not start at an indexed page.
@MainActor
final class TextWindowPager {
    let document: TextViewerDocument
    let units: [UInt16]
    let typesetting: TextPageTypesetting
    /// The pages are the book index's.
    let isExact: Bool
    fileprivate struct Cuts: Sendable {
        var starts: [Int]
        var isComplete: Bool
        var estimate = 512
        /// No page starts at or after this unit.
        let end: Int
    }

    private var cuts: Cuts
    /// Page starts as UTF-16 offsets into the window text.
    var starts: [Int] { cuts.starts }
    var isComplete: Bool { cuts.isComplete }
    /// Where the last page ends: the window's navigable end (an exact window's last indexed page
    /// end). Text after it is only layout context, also when this window's pages are cut here
    /// because the typesetting changed: a page showing it would repeat it in the next window.
    var end: Int { cuts.end }
    private let fitter: any TextPageFitting & Sendable

    /// `prepared` is this document's `precut` result; its pages are used when cut for `typesetting`.
    init(document: TextViewerDocument, typesetting: TextPageTypesetting, prepared: TextPreparedPages? = nil) {
        self.document = document
        let units = prepared?.units ?? Array(document.text.utf16)
        self.units = units
        self.typesetting = typesetting
        fitter = typesetting.fitter
        let end = min(document.navigableLength, units.count)
        if let exact = document.exactPages, exact.typesetting == typesetting.key, !exact.ranges.isEmpty {
            cuts = Cuts(
                starts: exact.ranges.map { document.characterIndex(atOrAfter: $0.lowerBound) }, isComplete: true, end: end
            )
            isExact = true
        } else if let prepared, prepared.typesetting == typesetting {
            cuts = prepared.cuts
            isExact = false
        } else {
            cuts = Cuts(starts: [0], isComplete: end == 0, end: end)
            isExact = false
        }
    }

    /// Cuts a provisional window's first pages off the main thread, exactly as a pager for
    /// `typesetting` would: through the page holding the place `opening` shows and the two after
    /// it (the screen's pages and where the last ends), or every page for `.end`.
    nonisolated static func precut(
        _ document: TextViewerDocument, typesetting: TextPageTypesetting, opening: TextOpening
    ) throws -> TextPreparedPages {
        let units = Array(document.text.utf16)
        let end = min(document.navigableLength, units.count)
        var cuts = Cuts(starts: [0], isComplete: end == 0, end: end)
        let fitter = typesetting.fitter
        let target: Int
        switch opening {
        case .start: target = 0
        case .end: target = .max
        case .offset(let offset): target = document.character(atOrAfter: offset)
        }
        while !cuts.isComplete {
            let page = cuts.starts.lastIndex { $0 <= target } ?? 0
            if cuts.starts.count > page + 2 { break }
            try Task.checkCancellation()
            _ = cutNext(&cuts, document: document, units: units, fitter: fitter)
        }
        return TextPreparedPages(typesetting: typesetting, units: units, cuts: cuts)
    }

    /// Whether `character` is shown by one of this window's pages (not layout context past them).
    func shows(_ character: Int) -> Bool {
        character >= 0 && character < end
    }

    var count: Int { starts.count }

    func beginsParagraph(at start: Int) -> Bool {
        Self.beginsParagraph(at: start, document: document, units: units)
    }

    private nonisolated static func beginsParagraph(at start: Int, document: TextViewerDocument, units: [UInt16]) -> Bool {
        start == 0 ? document.leadingContinuation == nil : TextStreamingPaginator.beginsParagraph(after: start, in: units)
    }

    /// Cuts the page after the last one cut so far; false once the window is fully cut.
    @discardableResult
    func cutNext() -> Bool {
        Self.cutNext(&cuts, document: document, units: units, fitter: fitter)
    }

    private nonisolated static func cutNext(
        _ cuts: inout Cuts, document: TextViewerDocument, units: [UInt16], fitter: any TextPageFitting
    ) -> Bool {
        guard !cuts.isComplete, let start = cuts.starts.last else { return false }
        let length = (try? TextStreamingPaginator.pageLength(
            in: units, from: start, beginsParagraph: beginsParagraph(at: start, document: document, units: units),
            estimate: cuts.estimate, fitter: fitter
        )) ?? (units.count - start)
        var next = start + max(1, length)
        // As the index does: a page never starts on a unit sharing the previous unit's source byte.
        while next < cuts.end, let byte = document.byteOffset(at: next), let previous = document.byteOffset(at: next - 1),
              byte <= previous {
            next += 1
        }
        guard next < cuts.end else {
            cuts.isComplete = true
            return false
        }
        cuts.starts.append(next)
        cuts.estimate = max(64, next / max(1, cuts.starts.count - 1))
        return true
    }

    /// The page holding `character`, cutting pages up to it as needed.
    func page(containing character: Int) -> Int {
        while let last = starts.last, last <= character, cutNext() {}
        return starts.lastIndex { $0 <= character } ?? 0
    }

    /// Whether page `index` exists, cutting up to it as needed.
    func hasPage(_ index: Int) -> Bool {
        while index >= starts.count, cutNext() {}
        return index >= 0 && index < starts.count
    }

    /// The characters page `index` shows.
    func range(_ index: Int) -> NSRange {
        _ = hasPage(index + 1)
        let start = starts[index]
        let stop = index + 1 < starts.count ? starts[index + 1] : end
        return NSRange(location: start, length: max(0, stop - start))
    }

    /// The characters a page view lays out to show page `index` exactly as it was cut.
    func layoutRange(_ index: Int) -> NSRange {
        let shown = range(index)
        let stop = TextStreamingPaginator.layoutEnd(in: units, pageStart: shown.location, pageEnd: NSMaxRange(shown))
        return NSRange(location: shown.location, length: stop - shown.location)
    }

    func text(_ range: NSRange) -> String {
        String(decoding: units[range.location..<NSMaxRange(range)], as: UTF16.self)
    }

    /// Measures the remaining pages off-main. Navigation can still cut a needed page immediately;
    /// both runs extend the same prefix with the same fitter and estimate.
    func finish(_ completion: @escaping @MainActor () -> Void) -> Task<Void, Never>? {
        guard !isComplete else { return nil }
        let worker = Task.detached(priority: .utility) { [document, units, fitter, initial = cuts] in
            var result = initial
            while !result.isComplete {
                try Task.checkCancellation()
                _ = Self.cutNext(&result, document: document, units: units, fitter: fitter)
            }
            return result
        }
        return Task { @MainActor [weak self] in
            let result = try? await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard let self, !Task.isCancelled, let result else { return }
            cuts = result
            completion()
        }
    }
}

/// A window's first pages and display units, cut off the main thread (`TextWindowPager.precut`).
struct TextPreparedPages: Sendable {
    let typesetting: TextPageTypesetting
    let units: [UInt16]
    fileprivate let cuts: TextWindowPager.Cuts
}
