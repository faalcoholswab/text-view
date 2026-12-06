import Foundation

// Reflow never joins across segment boundaries, bounding how far an exact seek looks back.
public final class TextDisplayStream {
    public static let segmentBytes: UInt64 = 64 * 1024
    public static let decisionLineUnits = 4096

    public private(set) var units: [UInt16] = []
    public private(set) var offsets: [UInt64] = []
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
    private var rawEnd: UInt64
    private var scan = 0
    private var lineStart = 0
    private var segmentLimit: UInt64 = 0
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

    public static func open(loader: FileTextChunkLoader, reflow: TextReflow.Plan) async throws -> TextDisplayStream {
        let start = await loader.contentRange.lowerBound
        let stream = TextDisplayStream(loader: loader, reflow: reflow, start: start, verbatim: false)
        stream.finishIfEnded()
        return stream
    }

    // `position` must be a scalar boundary; reflow may move the first display unit past it.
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
            let stream = TextDisplayStream(loader: loader, reflow: reflow, start: target, verbatim: true)
            stream.finishIfEnded()
            return (stream, false)
        }
        let stream = TextDisplayStream(loader: loader, reflow: reflow, start: start.offset, verbatim: false)
        stream.finishIfEnded()
        // U+2028 at a segment boundary ends the line, not the paragraph.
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
                    // Defer a trailing CR until the next chunk can distinguish CR from CRLF.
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

    private static func isBreak(_ unit: UInt16) -> Bool {
        unit == 0x0A || unit == 0x0D || unit == 0x2028 || unit == 0x2029
    }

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
        guard let last = units.last, isBreak(last) else { return nil }
        if last == 0x0D, let following = try await loader.chunk(startingAt: target),
           following.text.utf16.first == 0x0A {
            return nil
        }
        return (target, last)
    }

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
