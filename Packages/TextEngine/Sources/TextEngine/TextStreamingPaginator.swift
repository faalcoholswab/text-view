import Foundation

/// Measures one page. The app implements this with Core Text; tests use a fixed-size stand-in.
public protocol TextPageFitting {
    /// How many UTF-16 units from the start of `text` fit on one page that starts there. `text`
    /// ends at a paragraph boundary or the document end; `beginsParagraph` is false when it starts
    /// inside a paragraph (so its first line has no first-line indent). Return the whole length
    /// when everything fits; the paginator then offers a longer span unless this is the end.
    func pageLength(of text: String, beginsParagraph: Bool) throws -> Int
}

/// Cuts a whole file into pages in one forward pass, holding only a bounded window of display
/// text read through `TextDisplayStream`, the same text the reader's exact windows show.
///
/// A page is measured on a span of text from its start: up to a paragraph end, doubled until the
/// page is shorter than the span, and never longer than `maximumSpanUnits`. Text without a
/// paragraph end for that long (such as a file without line breaks) is measured on exactly
/// `maximumSpanUnits` units; a page that fills such a span ends there and the next page
/// continues inside the paragraph.
public enum TextStreamingPaginator {
    public static let maximumSpanUnits = 32 * 1024
    private static let dropConsumedAboveUnits = 256 * 1024
    private static let initialPageEstimate = 1024

    /// - Parameter pace: Called after every page and every read of the file with the pages cut so
    ///   far; throttle, yield or throw for cancellation there.
    /// - Parameter checkpoint: Called with a resumable prefix after each non-final page.
    public static func paginate<Fitter: TextPageFitting>(
        fileURL: URL, encoding: TextEncodingKind, reflow: TextReflow.Plan,
        fingerprint: TextPaginationFingerprint, fitter: Fitter,
        chunkSize: Int = FileTextChunkLoader.defaultChunkSize,
        resumeFrom: TextPaginationIndex? = nil,
        checkpoint: ((TextPaginationIndex) throws -> Void)? = nil,
        pace: (Int) async throws -> Void = { _ in }
    ) async throws -> TextPaginationIndex {
        let loader = try FileTextChunkLoader(fileURL: fileURL, encodingOverride: encoding, chunkSize: chunkSize)
        do {
            let index = try await cut(
                loader, reflow: reflow, fingerprint: fingerprint, fitter: fitter,
                resumeFrom: resumeFrom, checkpoint: checkpoint, pace: pace
            )
            await loader.close()
            return index
        } catch {
            await loader.close()
            throw error
        }
    }

    private static func cut<Fitter: TextPageFitting>(
        _ loader: FileTextChunkLoader, reflow: TextReflow.Plan, fingerprint: TextPaginationFingerprint,
        fitter: Fitter, resumeFrom: TextPaginationIndex?, checkpoint: ((TextPaginationIndex) throws -> Void)?,
        pace: (Int) async throws -> Void
    ) async throws -> TextPaginationIndex {
        let fileSize = loader.fileSize
        var pageStart = await loader.contentRange.lowerBound
        var index = TextPaginationIndex(fingerprint: fingerprint, fileSize: fileSize, contentStartByteOffset: pageStart)
        var cursor = 0
        var paragraphs = ParagraphScan()
        var beginsParagraph = true
        var estimate = initialPageEstimate
        var totalUnits = 0
        let stream: TextDisplayStream
        if let resumeFrom, resumeFrom.fingerprint == fingerprint, resumeFrom.fileSize == fileSize,
           resumeFrom.pages.first?.startByteOffset == pageStart, let end = resumeFrom.pages.last?.endByteOffset,
           end < fileSize, let units = resumeFrom.resumeUnits {
            let reopened = try await TextDisplayStream.open(loader: loader, reflow: reflow, at: end)
            stream = reopened.stream
            beginsParagraph = reopened.beginsParagraph
            pageStart = end
            index = resumeFrom
            totalUnits = units
            estimate = max(64, totalUnits / index.pageCount)
        } else {
            stream = try await TextDisplayStream.open(loader: loader, reflow: reflow)
        }
        func refill() async throws {
            try await stream.refill()
            try await pace(index.pageCount)
        }
        while true {
            try Task.checkCancellation()
            if cursor >= stream.units.count {
                if stream.isAtEnd { break }
                try await refill()
                continue
            }
            var span = min(max(min(estimate, maximumSpanUnits) * 2, 64), maximumSpanUnits)
            var length: Int
            while true {
                var spanEnd = paragraphs.spanEnd(in: stream.units, from: cursor, span: span, isAtEnd: stream.isAtEnd)
                while spanEnd == nil {
                    try await refill()
                    spanEnd = paragraphs.spanEnd(in: stream.units, from: cursor, span: span, isAtEnd: stream.isAtEnd)
                }
                let end = spanEnd ?? stream.units.count
                let text = TextUnits.string(stream.units[cursor..<end])
                length = min(max(1, try fitter.pageLength(of: text, beginsParagraph: beginsParagraph)), end - cursor)
                let reachesDocumentEnd = end == stream.units.count && stream.isAtEnd
                if length < end - cursor || reachesDocumentEnd || span >= maximumSpanUnits { break }
                span = min(span * 2, maximumSpanUnits)
            }
            var next = cursor + length
            // Never split a surrogate pair, and always move to a later source byte.
            while next < stream.units.count,
                  stream.offsets[next] <= stream.offsets[next - 1] || TextBoundaries.isLowSurrogate(stream.units[next]) {
                next += 1
            }
            let pageEnd = next < stream.units.count ? stream.offsets[next] : fileSize
            if next >= stream.units.count && !stream.isAtEnd {
                // Only a run of units sharing one source byte reached the buffer end; read on.
                try await refill()
                continue
            }
            index.append(startByteOffset: pageStart, endByteOffset: max(pageEnd, pageStart + 1))
            totalUnits += next - cursor
            estimate = max(64, totalUnits / max(1, index.pageCount))
            beginsParagraph = Self.beginsParagraph(after: next, in: stream.units)
            pageStart = pageEnd
            cursor = next
            if cursor > dropConsumedAboveUnits {
                stream.dropFirst(cursor)
                cursor = 0
                paragraphs = ParagraphScan()
            }
            if let checkpoint, pageEnd < fileSize {
                index.resumeUnits = totalUnits
                try checkpoint(index)
            }
            try await pace(index.pageCount)
            if pageEnd >= fileSize { break }
        }
        index.markComplete()
        return index
    }

    /// One page of in-memory text that ends where `units` ends, such as a loaded reader window,
    /// measured the same way as a page of the whole file: spans end at paragraph boundaries and
    /// grow until the page is shorter than the span. Never ends inside a surrogate pair.
    public static func pageLength<Fitter: TextPageFitting>(
        in units: [UInt16], from start: Int, beginsParagraph: Bool, estimate: Int = 1024, fitter: Fitter
    ) throws -> Int {
        guard start < units.count else { return 0 }
        var span = min(max(estimate * 2, 64), maximumSpanUnits)
        var paragraphs = ParagraphScan()
        var length: Int
        while true {
            let end = paragraphs.spanEnd(in: units, from: start, span: span, isAtEnd: true) ?? units.count
            let text = TextUnits.string(units[start..<end])
            length = min(max(1, try fitter.pageLength(of: text, beginsParagraph: beginsParagraph)), end - start)
            if length < end - start || end == units.count || span >= maximumSpanUnits { break }
            span = min(span * 2, maximumSpanUnits)
        }
        while start + length < units.count, TextBoundaries.isLowSurrogate(units[start + length]) { length += 1 }
        return length
    }

    private struct ParagraphScan {
        // Reusable across appends, but not a buffer drop. An unresolved trailing CR stays outside.
        private var breakFree = 0..<0

        mutating func end(in units: [UInt16], atOrAfter position: Int, limit: Int) -> Int? {
            let start = max(0, position)
            let stop = min(limit, units.count)
            guard start < stop else { return nil }
            var index = breakFree.contains(start) ? breakFree.upperBound : start
            defer { breakFree = start..<index }
            while index < stop {
                switch units[index] {
                case 0x0A, 0x2029: return index + 1
                case 0x0D:
                    guard index + 1 < units.count else { return nil }
                    if units[index + 1] != 0x0A { return index + 1 }
                default: break
                }
                index += 1
            }
            return nil
        }

        mutating func spanEnd(in units: [UInt16], from start: Int, span: Int, isAtEnd: Bool) -> Int? {
            let limit = start + TextStreamingPaginator.maximumSpanUnits
            if let paragraphEnd = end(in: units, atOrAfter: start + span, limit: limit) { return paragraphEnd }
            if units.count > limit {
                return TextBoundaries.isLowSurrogate(units[limit]) ? limit - 1 : limit
            }
            return isAtEnd ? units.count : nil
        }
    }

    /// The text a page view lays out to show the page `pageStart..<pageEnd` of `units` exactly as
    /// it was measured: through the paragraph end after the page (whose lines are laid out the same
    /// whatever follows that paragraph), never past `maximumSpanUnits` from the page start.
    public static func layoutEnd(in units: [UInt16], pageStart: Int, pageEnd: Int) -> Int {
        guard pageEnd < units.count else { return units.count }
        if pageEnd > pageStart, beginsParagraph(after: pageEnd, in: units) { return pageEnd }
        let limit = min(pageStart + maximumSpanUnits, units.count)
        var paragraphs = ParagraphScan()
        return paragraphs.end(in: units, atOrAfter: pageEnd, limit: limit) ?? max(pageEnd, limit)
    }

    /// Whether a page starting at `position` starts a paragraph: after a line break or at the start.
    public static func beginsParagraph(after position: Int, in units: [UInt16]) -> Bool {
        guard position > 0 else { return true }
        switch units[position - 1] {
        case 0x0A, 0x2029: return true
        case 0x0D: return position >= units.count || units[position] != 0x0A
        default: return false
        }
    }

    /// The index right after the first line break at or after `position`. A CR directly followed
    /// by LF ends after the LF; a CR in the final unit is not used, since an LF may follow it.
    public static func paragraphEnd(in units: [UInt16], atOrAfter position: Int) -> Int? {
        var paragraphs = ParagraphScan()
        return paragraphs.end(in: units, atOrAfter: position, limit: units.count)
    }
}
