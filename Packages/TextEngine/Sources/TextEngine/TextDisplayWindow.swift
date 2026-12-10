import Foundation

// Layout can extend past `endByte`; navigation and speech cannot.
public struct TextDisplayWindow: Sendable, Equatable {
    public let units: [UInt16]
    public let offsets: [UInt64]
    public let beginsParagraph: Bool
    public let firstByte: UInt64
    public let endByte: UInt64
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
        self.navigableCount = min(max(0, navigableCount ?? units.count), units.count)
    }

    public func applying(_ options: TextDisplayTransform.Options, anchorBounds: Bool = true) -> TextDisplayWindow {
        guard options.mutatesText else { return self }
        let mapped = TextDisplayTransform.apply(
            units: units, byteOffsets: offsets, navigableCount: navigableCount, fallbackByte: firstByte,
            anchorBounds: anchorBounds, options: options
        )
        return TextDisplayWindow(
            units: mapped.units, offsets: mapped.offsets, beginsParagraph: beginsParagraph,
            firstByte: firstByte, endByte: endByte, navigableCount: mapped.navigableCount
        )
    }

    public func navigates(_ offset: UInt64) -> Bool {
        offset >= firstByte && offset < endByte
    }

    public func sourceByte(atCursor cursor: Int) -> UInt64 {
        Self.sourceByte(atCursor: cursor, offsets: offsets, navigableCount: navigableCount, endByte: endByte)
    }

    public static func sourceByte(atCursor cursor: Int, offsets: [UInt64], navigableCount: Int, endByte: UInt64) -> UInt64 {
        let count = min(navigableCount, offsets.count)
        guard count > 0, cursor < count else { return endByte }
        return offsets[max(0, cursor)]
    }

    // `start` must be a scalar boundary; `layoutPageStart` is the start of the last page.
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
