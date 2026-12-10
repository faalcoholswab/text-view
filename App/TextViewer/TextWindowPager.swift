import Foundation
import TextEngine
import UIKit

@MainActor
final class TextWindowPager {
    let document: TextViewerDocument
    let units: [UInt16]
    let typesetting: TextPageTypesetting
    let isExact: Bool
    fileprivate struct Cuts: Sendable {
        var starts: [Int]
        var isComplete: Bool
        var estimate = 512
        let end: Int
    }

    private var cuts: Cuts
    var starts: [Int] { cuts.starts }
    var isComplete: Bool { cuts.isComplete }
    var end: Int { cuts.end }

    init(document: TextViewerDocument, typesetting: TextPageTypesetting, prepared: TextPreparedPages? = nil) {
        self.document = document
        let units = prepared?.units ?? Array(document.text.utf16)
        self.units = units
        self.typesetting = typesetting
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

    nonisolated static func precut(
        _ document: TextViewerDocument, typesetting: TextPageTypesetting, opening: TextOpening
    ) throws -> TextPreparedPages {
        let units = Array(document.text.utf16)
        let end = min(document.navigableLength, units.count)
        var cuts = Cuts(starts: [0], isComplete: end == 0, end: end)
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
            _ = cutNext(&cuts, document: document, units: units, typesetting: typesetting)
        }
        return TextPreparedPages(typesetting: typesetting, units: units, cuts: cuts)
    }

    func leadingContext(before start: Int) -> String {
        Self.leadingContext(before: start, document: document, units: units, typesetting: typesetting)
    }

    private nonisolated static func leadingContext(
        before start: Int, document: TextViewerDocument, units: [UInt16], typesetting: TextPageTypesetting
    ) -> String {
        guard typesetting.hasTextStyling else { return "" }
        return TextPageTypesetting.leadingContext(in: units, before: start, prefix: document.leadingContext)
    }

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

    @discardableResult
    func cutNext() -> Bool {
        Self.cutNext(&cuts, document: document, units: units, typesetting: typesetting)
    }

    private nonisolated static func cutNext(
        _ cuts: inout Cuts, document: TextViewerDocument, units: [UInt16], typesetting: TextPageTypesetting
    ) -> Bool {
        guard !cuts.isComplete, let start = cuts.starts.last else { return false }
        let fitter = typesetting.fitter(
            leadingContext: leadingContext(before: start, document: document, units: units, typesetting: typesetting)
        )
        let length = (try? TextStreamingPaginator.pageLength(
            in: units, from: start, beginsParagraph: beginsParagraph(at: start, document: document, units: units),
            estimate: cuts.estimate, fitter: fitter
        )) ?? (units.count - start)
        var next = start + max(1, length)
        if next < cuts.end, sharesByte(next, document: document) {
            var runStart = next
            while runStart > start, sharesByte(runStart, document: document) { runStart -= 1 }
            if runStart > start, UTF16.isTrailSurrogate(units[runStart]) { runStart -= 1 }
            if runStart > start { next = runStart }
        }
        guard next < cuts.end else {
            cuts.isComplete = true
            return false
        }
        cuts.starts.append(next)
        cuts.estimate = max(64, next / max(1, cuts.starts.count - 1))
        return true
    }

    private nonisolated static func sharesByte(_ index: Int, document: TextViewerDocument) -> Bool {
        guard let byte = document.byteOffset(at: index), let previous = document.byteOffset(at: index - 1) else {
            return false
        }
        return byte <= previous
    }

    func page(containing character: Int) -> Int {
        while let last = starts.last, last <= character, cutNext() {}
        return starts.lastIndex { $0 <= character } ?? 0
    }

    func hasPage(_ index: Int) -> Bool {
        while index >= starts.count, cutNext() {}
        return index >= 0 && index < starts.count
    }

    func range(_ index: Int) -> NSRange {
        _ = hasPage(index + 1)
        let start = starts[index]
        let stop = index + 1 < starts.count ? starts[index + 1] : end
        return NSRange(location: start, length: max(0, stop - start))
    }

    func layoutRange(_ index: Int) -> NSRange {
        let shown = range(index)
        let stop = TextStreamingPaginator.layoutEnd(in: units, pageStart: shown.location, pageEnd: NSMaxRange(shown))
        return NSRange(location: shown.location, length: stop - shown.location)
    }

    func text(_ range: NSRange) -> String {
        String(decoding: units[range.location..<NSMaxRange(range)], as: UTF16.self)
    }

    func finish(_ completion: @escaping @MainActor () -> Void) -> Task<Void, Never>? {
        guard !isComplete else { return nil }
        let worker = Task.detached(priority: .utility) { [document, units, typesetting, initial = cuts] in
            var result = initial
            while !result.isComplete {
                try Task.checkCancellation()
                _ = Self.cutNext(&result, document: document, units: units, typesetting: typesetting)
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

struct TextPreparedPages: Sendable {
    let typesetting: TextPageTypesetting
    let units: [UInt16]
    fileprivate let cuts: TextWindowPager.Cuts
}
