import Foundation

/// The display units of one reader window and the source byte of each, as a `TextDisplayStream`
/// of the whole content has them. Provisional and indexed windows are both read this way, so the
/// same source bytes are reflowed (joined) the same way whichever kind of window shows them.
///
/// A window covers the source bytes `firstByte..<endByte`; the next window starts at `endByte`.
/// An indexed window may carry units past `endByte` (`units[navigableCount...]`) only as layout
/// context for its last page: they are never a page, a reading position or a spoken word's home.
public struct TextDisplayWindow: Sendable, Equatable {
    public let units: [UInt16]
    public let offsets: [UInt64]
    /// Whether `units[0]` begins a paragraph in the whole stream.
    public let beginsParagraph: Bool
    public let firstByte: UInt64
    public let endByte: UInt64
    /// The units before this index lie in `firstByte..<endByte`; the rest is layout context.
    public let navigableCount: Int

    public init(
        units: [UInt16], offsets: [UInt64], beginsParagraph: Bool, firstByte: UInt64, endByte: UInt64,
        navigableCount: Int? = nil
    ) {
        precondition(units.count == offsets.count, "A source byte is required for every UTF-16 unit")
        self.units = units
        self.offsets = offsets
        self.beginsParagraph = beginsParagraph
        self.firstByte = firstByte
        self.endByte = endByte
        self.navigableCount = min(navigableCount ?? units.count, units.count)
    }

    /// Whether `offset` belongs to this window rather than to a neighbor (layout context included).
    public func navigates(_ offset: UInt64) -> Bool {
        offset >= firstByte && offset < endByte
    }

    /// The source byte of a UTF-16 cursor into the navigable units: the byte of the unit at
    /// `cursor`, or `endByte` for a cursor at or past their end (the exclusive end of the window,
    /// where the following window starts).
    public func sourceByte(atCursor cursor: Int) -> UInt64 {
        Self.sourceByte(atCursor: cursor, offsets: offsets, navigableCount: navigableCount, endByte: endByte)
    }

    public static func sourceByte(atCursor cursor: Int, offsets: [UInt64], navigableCount: Int, endByte: UInt64) -> UInt64 {
        let count = min(navigableCount, offsets.count)
        return cursor >= count ? endByte : offsets[max(0, cursor)]
    }

    /// Reads the display units of the source bytes `start..<end` through `TextDisplayStream`.
    /// `start` must be a scalar boundary (a page or line start, the end of an earlier window).
    ///
    /// - Parameter layoutPageStart: The first byte of the window's last page. When set, the units
    ///   after `end` through that page's layout end (`TextStreamingPaginator.layoutEnd`) are kept
    ///   as layout context, so the last page lays out exactly as the index measured it.
    public static func read(
        loader: FileTextChunkLoader, reflow: TextReflow.Plan, from start: UInt64, to end: UInt64,
        layoutPageStart: UInt64? = nil
    ) async throws -> TextDisplayWindow {
        let (stream, beginsParagraph) = try await TextDisplayStream.open(loader: loader, reflow: reflow, at: start)
        var units: [UInt16] = []
        var offsets: [UInt64] = []
        func take() {
            units += stream.units
            offsets += stream.offsets
            stream.dropFirst(stream.units.count)
        }
        take()
        while !stream.isAtEnd, (offsets.last ?? start) < end {
            try await stream.refill()
            take()
        }
        let endIndex = offsets.firstIndex { $0 >= end } ?? units.count
        var keep = endIndex
        if let layoutPageStart {
            let lastStart = offsets.firstIndex { $0 >= layoutPageStart } ?? units.count
            func hasContext() -> Bool {
                endIndex >= units.count && stream.isAtEnd
                    || TextStreamingPaginator.beginsParagraph(after: endIndex, in: units) && endIndex < units.count
                    || TextStreamingPaginator.paragraphEnd(in: units, atOrAfter: endIndex) != nil
                    || units.count >= lastStart + TextStreamingPaginator.maximumSpanUnits
            }
            while !stream.isAtEnd, !hasContext() {
                try await stream.refill()
                take()
            }
            keep = TextStreamingPaginator.layoutEnd(in: units, pageStart: lastStart, pageEnd: endIndex)
        }
        units.removeSubrange(keep...)
        offsets.removeSubrange(keep...)
        return TextDisplayWindow(
            units: units, offsets: offsets, beginsParagraph: beginsParagraph, firstByte: start, endByte: end,
            navigableCount: endIndex
        )
    }
}
