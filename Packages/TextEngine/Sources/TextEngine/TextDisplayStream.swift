import Foundation

/// The display units (decoded, then reflowed) of a file and the source byte of each, read forward
/// in bounded memory. The background page index and the reader's exact windows both read text
/// through this type, so a window opened at any page start shows exactly the units the index cut.
///
/// Reflow runs per segment, which makes it local. Segments start at anchors: the content start
/// and, for every k, the first line start at or after k × `segmentBytes`. Inside a segment every
/// line break may be joined except the segment's last one. The segment's last line takes part in
/// the join decision for the break before it with at most `decisionLineUnits` units; past those
/// it is passed through verbatim. (`TextReflow` never changes a line's own units, only breaks.)
/// So a stream opened at any position needs at most one segment of text before it.
public final class TextDisplayStream {
    public static let segmentBytes: UInt64 = 64 * 1024
    public static let decisionLineUnits = 4096

    /// Display units read so far and not yet dropped, with their source bytes.
    public private(set) var units: [UInt16] = []
    public private(set) var offsets: [UInt64] = []
    /// The whole file has been read and every unit is in `units`.
    public private(set) var isAtEnd = false
    public let fileSize: UInt64

    private enum Next {
        case starting(UInt64)
        case after(TextChunk)
    }

    private let loader: FileTextChunkLoader
    private let reflow: TextReflow.Plan
    private var next: Next
    private var inputEnded = false
    private var raw: [UInt16] = []
    private var rawOffsets: [UInt64] = []
    /// The source byte right after the last raw unit.
    private var rawEnd: UInt64
    private var scan = 0
    private var lineStart = 0
    private var segmentLimit: UInt64 = 0
    /// In a segment's last line past its decision units: units pass through until the next line start.
    private var verbatim: Bool

    private init(loader: FileTextChunkLoader, reflow: TextReflow.Plan, start: UInt64, verbatim: Bool) {
        self.loader = loader
        self.reflow = reflow
        fileSize = loader.fileSize
        next = .starting(start)
        rawEnd = start
        self.verbatim = verbatim
        if start >= fileSize { inputEnded = true }
        if !verbatim { beginSegment(at: start) }
    }

    /// A stream of the whole content, from its first byte.
    public static func open(loader: FileTextChunkLoader, reflow: TextReflow.Plan) async throws -> TextDisplayStream {
        let start = await loader.contentRange.lowerBound
        let stream = TextDisplayStream(loader: loader, reflow: reflow, start: start, verbatim: false)
        stream.finishIfEnded()
        return stream
    }

    /// A stream whose first unit is the first display unit at or after `position`, which must be a
    /// scalar boundary (a page start, a line start or the content start), and whether that unit
    /// begins a paragraph, exactly as a stream of the whole content would have them.
    public static func open(
        loader: FileTextChunkLoader, reflow: TextReflow.Plan, at position: UInt64
    ) async throws -> (stream: TextDisplayStream, beginsParagraph: Bool) {
        let contentStart = await loader.contentRange.lowerBound
        let target = min(max(position, contentStart), loader.fileSize)
        if target == contentStart {
            return (try await open(loader: loader, reflow: reflow), true)
        }
        if reflow == .preserve {
            let stream = TextDisplayStream(loader: loader, reflow: reflow, start: target, verbatim: true)
            stream.finishIfEnded()
            return (stream, try await preservedBreakBefore(target, loader: loader))
        }
        let grid = target / segmentBytes * segmentBytes
        let start: (offset: UInt64, breakUnit: UInt16?)? = grid <= contentStart
            ? (contentStart, nil)
            : try await firstLineStart(from: grid, through: target, loader: loader)
        guard let start else {
            // `target` lies in a line that started before `grid`: the last line of its segment,
            // whose remaining units and break pass through verbatim. It is not a line start.
            let stream = TextDisplayStream(loader: loader, reflow: reflow, start: target, verbatim: true)
            stream.finishIfEnded()
            return (stream, false)
        }
        let stream = TextDisplayStream(loader: loader, reflow: reflow, start: start.offset, verbatim: false)
        stream.finishIfEnded()
        // The display unit before the anchor is the line break that ends the previous segment,
        // which reflow never joins: the whole stream has it right before the anchor too, so a
        // line separator (U+2028) there continues the paragraph exactly as in the index.
        var previous = start.breakUnit
        while true {
            try Task.checkCancellation()
            if let index = stream.offsets.firstIndex(where: { $0 >= target }) {
                if index > 0 { previous = stream.units[index - 1] }
                stream.dropFirst(index)
                break
            }
            previous = stream.units.last ?? previous
            stream.dropFirst(stream.units.count)
            if stream.isAtEnd { break }
            try await stream.refill()
        }
        let begins: Bool
        switch previous {
        case nil: begins = true
        case 0x0A?, 0x2029?: begins = true
        case 0x0D?:
            while stream.units.isEmpty, !stream.isAtEnd { try await stream.refill() }
            begins = stream.units.first != 0x0A
        default: begins = false
        }
        return (stream, begins)
    }

    /// Reads the next chunk of the file into `units`; does nothing at the end.
    public func refill() async throws {
        try Task.checkCancellation()
        guard !isAtEnd else { return }
        if !inputEnded {
            let read: FileTextChunkLoader.ChunkRead?
            switch next {
            case .starting(let start): read = try await loader.chunk(startingAt: start, mappingOffsets: true)
            case .after(let previous): read = try await loader.chunk(after: previous, mappingOffsets: true)
            }
            if let (chunk, chunkOffsets) = read, !chunk.byteRange.isEmpty {
                next = .after(chunk)
                let chunkUnits = TextUnits.utf16(chunk.text)
                guard chunkUnits.count == chunkOffsets.count else { throw TextLoadingError.readFailed }
                if reflow == .preserve {
                    units += chunkUnits
                    offsets += chunkOffsets
                } else {
                    raw += chunkUnits
                    rawOffsets += chunkOffsets
                }
                rawEnd = chunk.byteRange.upperBound
                if rawEnd >= fileSize { inputEnded = true }
            } else {
                inputEnded = true
            }
        }
        process()
    }

    public func dropFirst(_ count: Int) {
        guard count > 0 else { return }
        units.removeFirst(count)
        offsets.removeFirst(count)
    }

    // MARK: Segmented reflow

    private func finishIfEnded() {
        if inputEnded { process() }
    }

    private func beginSegment(at offset: UInt64) {
        segmentLimit = (offset / Self.segmentBytes + 1) * Self.segmentBytes
        lineStart = 0
    }

    private func process() {
        if reflow == .preserve {
            if inputEnded { isAtEnd = true }
            return
        }
        scanning: while scan < raw.count {
            if !verbatim, rawOffsets[scan] >= segmentLimit, scan - lineStart >= Self.decisionLineUnits {
                // The segment's last line is long: its first decision units take part in reflow,
                // the rest passes through.
                flush(lineStart + Self.decisionLineUnits, reflowing: true)
                verbatim = true
            }
            let unit = raw[scan]
            var nextLineStart: Int?
            switch unit {
            case 0x0A, 0x2028, 0x2029:
                nextLineStart = scan + 1
            case 0x0D:
                if scan + 1 < raw.count {
                    if raw[scan + 1] != 0x0A { nextLineStart = scan + 1 }
                } else if inputEnded {
                    nextLineStart = scan + 1
                } else {
                    // An LF may follow in the next chunk.
                    break scanning
                }
            default:
                break
            }
            scan += 1
            guard let start = nextLineStart else { continue }
            let offset = start < raw.count ? rawOffsets[start] : rawEnd
            if verbatim {
                flush(start, reflowing: false)
                verbatim = false
                beginSegment(at: offset)
            } else if offset >= segmentLimit {
                flush(start, reflowing: true)
                beginSegment(at: offset)
            } else {
                lineStart = start
            }
        }
        if verbatim { flush(scan, reflowing: false) }
        if inputEnded, scan >= raw.count {
            flush(raw.count, reflowing: !verbatim)
            isAtEnd = true
        }
    }

    /// Moves the first `count` raw units to the display units, reflowing them as one segment.
    private func flush(_ count: Int, reflowing: Bool) {
        guard count > 0 else { return }
        var part = Array(raw[..<count])
        var partOffsets = Array(rawOffsets[..<count])
        if reflowing { TextReflow.apply(reflow, units: &part, byteOffsets: &partOffsets) }
        units += part
        offsets += partOffsets
        raw.removeFirst(count)
        rawOffsets.removeFirst(count)
        scan = max(0, scan - count)
        lineStart = max(0, lineStart - count)
    }

    // MARK: Opening inside the file

    private static func isBreak(_ unit: UInt16) -> Bool {
        unit == 0x0A || unit == 0x0D || unit == 0x2028 || unit == 0x2029
    }

    /// The first line start in `grid...target`, from the decoded text before `target`, with the
    /// final unit of the line break before it (LF for CRLF; nil at the content start).
    private static func firstLineStart(
        from grid: UInt64, through target: UInt64, loader: FileTextChunkLoader
    ) async throws -> (offset: UInt64, breakUnit: UInt16?)? {
        let contentStart = await loader.contentRange.lowerBound
        var chunks: [TextChunk] = []
        var cursor = try await loader.chunk(endingAt: target)
        while let chunk = cursor {
            try Task.checkCancellation()
            chunks.append(chunk)
            if chunk.byteRange.lowerBound < grid || chunk.byteRange.lowerBound <= contentStart { break }
            cursor = try await loader.chunk(before: chunk)
        }
        var units: [UInt16] = []
        var offsets: [UInt64] = []
        for chunk in chunks.reversed() {
            offsets += try await loader.sourceByteOffsets(in: chunk)
            units += TextUnits.utf16(chunk.text)
        }
        guard units.count == offsets.count else { throw TextLoadingError.readFailed }
        if let first = chunks.last, first.byteRange.lowerBound == contentStart, contentStart >= grid {
            return (contentStart, nil)
        }
        var index = 1
        while index < units.count {
            if offsets[index] >= grid, isBreak(units[index - 1]), !(units[index - 1] == 0x0D && units[index] == 0x0A) {
                return (offsets[index], units[index - 1])
            }
            index += 1
        }
        // A line may start exactly at `target`.
        guard let last = units.last, isBreak(last) else { return nil }
        if last == 0x0D, let following = try await loader.chunk(startingAt: target),
           following.text.utf16.first == 0x0A {
            return nil
        }
        return (target, last)
    }

    /// Without reflow, whether the unit before `position` ends a paragraph.
    private static func preservedBreakBefore(_ position: UInt64, loader: FileTextChunkLoader) async throws -> Bool {
        guard let previous = try await loader.chunk(endingAt: position)?.text.utf16.last else { return true }
        switch previous {
        case 0x0A, 0x2029: return true
        case 0x0D:
            guard let following = try await loader.chunk(startingAt: position) else { return true }
            return following.text.utf16.first != 0x0A
        default: return false
        }
    }
}
