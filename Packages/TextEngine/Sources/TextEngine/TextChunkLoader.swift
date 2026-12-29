import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct TextChunk: Sendable, Hashable {
    // Ranges use absolute bytes even when the initial BOM is skipped.
    public let byteRange: Range<UInt64>
    public let text: String
    public let encoding: TextEncodingKind
    public let lineStarts: [TextLineStart]
    var legacyEndProof: UUID? = nil
    var snapshotID: UUID? = nil
    var needsStartAlignment = false

    // Both halves of a surrogate pair map to the same source byte.
    public func utf16ByteOffsets(sourceBytes: [UInt8]) throws -> [UInt64] {
        try utf16ByteOffsets(sourceBytes: sourceBytes[...])
    }

    fileprivate func utf16ByteOffsets(sourceBytes: ArraySlice<UInt8>) throws -> [UInt64] {
        guard sourceBytes.count == byteRange.count else { throw TextLoadingError.readFailed }
        let encoding = encoding
        let base = byteRange.lowerBound
        let fast = text.utf8.withContiguousStorageIfAvailable { decoded in
            sourceBytes.withUnsafeBufferPointer { source in
                Self.utf16ByteOffsets(decoded: decoded, source: source, encoding: encoding, base: base)
            }
        }
        if let fast {
            guard let offsets = fast else { throw TextLoadingError.readFailed }
            return offsets
        }
        var offsets: [UInt64] = []
        offsets.reserveCapacity(text.utf16.count)
        var index = sourceBytes.startIndex
        for scalar in text.unicodeScalars {
            guard index < sourceBytes.endIndex else { throw TextLoadingError.readFailed }
            let byte = byteRange.lowerBound + UInt64(index - sourceBytes.startIndex)
            offsets.append(byte)
            if scalar.value > 0xFFFF { offsets.append(byte) }
            index += TextBoundaries.width(encoding, in: sourceBytes, at: index)
        }
        guard index == sourceBytes.endIndex else { throw TextLoadingError.readFailed }
        return offsets
    }

    @inline(__always)
    private static func utf16ByteOffsets(
        decoded: UnsafeBufferPointer<UInt8>, source: UnsafeBufferPointer<UInt8>, encoding: TextEncodingKind, base: UInt64
    ) -> [UInt64]? {
        var failed = false
        if case .utf8 = encoding, decoded.count == source.count,
           source.isEmpty || memcmp(decoded.baseAddress!, source.baseAddress!, source.count) == 0 {
            return [UInt64](unsafeUninitializedCapacity: TextUnits.utf16Count(decoded)) { out, initialized in
                for index in 0..<source.count {
                    let byte = source[index]
                    guard byte & 0xC0 != 0x80 else { continue }
                    out[initialized] = base + UInt64(index)
                    initialized += 1
                    if byte >= 0xF0 {
                        out[initialized] = base + UInt64(index)
                        initialized += 1
                    }
                }
            }
        }
        let offsets = [UInt64](unsafeUninitializedCapacity: TextUnits.utf16Count(decoded)) { out, initialized in
            var cursor = 0
            var index = 0
            while cursor < decoded.count {
                guard index < source.count else {
                    failed = true
                    return
                }
                let lead = decoded[cursor]
                let byte = base + UInt64(index)
                out[initialized] = byte
                initialized += 1
                if lead >= 0xF0 {
                    out[initialized] = byte
                    initialized += 1
                    cursor += 4
                } else {
                    cursor += lead < 0x80 ? 1 : lead < 0xE0 ? 2 : 3
                }
                index += TextBoundaries.width(encoding, in: source, at: index)
            }
            failed = index != source.count
        }
        return failed ? nil : offsets
    }

    public static func == (lhs: TextChunk, rhs: TextChunk) -> Bool {
        lhs.byteRange == rhs.byteRange && lhs.text == rhs.text && lhs.encoding == rhs.encoding
            && lhs.lineStarts == rhs.lineStarts
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(byteRange)
        hasher.combine(text)
        hasher.combine(encoding)
        hasher.combine(lineStarts)
    }
}

public enum TextLoadingError: Error, Equatable, Sendable {
    case fileUnavailable, readFailed, decoderUnavailable(TextEncodingKind)
}

// Reopen after replacement: an existing loader still reads its open snapshot.
public actor FileTextChunkLoader {
    private typealias Boundary = (offset: UInt64, isProven: Bool)
    typealias ChunkRead = (chunk: TextChunk, offsets: [UInt64])
    private typealias ForwardRead = (chunk: TextChunk, offsets: [UInt64], sourceBytes: ArraySlice<UInt8>)

    public static let defaultChunkSize = 64 * 1024
    public static let maximumChunkSize = 1024 * 1024
    private static let legacySeekWindow: UInt64 = 128 * 1024
    private static let legacyProbeSize: UInt64 = 4 * 1024
    private static let minimumCheckpointSpacing: UInt64 = 4096
    private static let targetCheckpointCount: UInt64 = 256
    public nonisolated let fileURL: URL
    public nonisolated let fileSize: UInt64
    public private(set) var detection: TextEncodingDetection

    private let chunkSize: Int
    private let checkpointSpacing: UInt64
    private let cache: TextChunkCache?
    private let snapshotID = UUID()
    private var handle: FileHandle?
    private var checkpoints: [UInt64] = []
    private(set) var bytesRead: UInt64 = 0

    public init(
        fileURL: URL, encodingOverride: TextEncodingKind? = nil,
        chunkSize: Int = FileTextChunkLoader.defaultChunkSize, cache: TextChunkCache? = nil
    ) throws {
        try Task.checkCancellation()
        guard fileURL.isFileURL else { throw TextLoadingError.fileUnavailable }
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: fileURL)
        } catch {
            throw TextLoadingError.fileUnavailable
        }
        let size: UInt64
        let detection: TextEncodingDetection
        do {
            do {
                size = try handle.seekToEnd()
            } catch {
                throw TextLoadingError.readFailed
            }
            detection = try Self.probe(handle, size: size, encodingOverride: encodingOverride)
        } catch {
            try? handle.close()
            throw error
        }
        self.fileURL = fileURL
        self.fileSize = size
        self.chunkSize = min(max(1, chunkSize), Self.maximumChunkSize)
        self.checkpointSpacing = min(
            UInt64(Self.defaultChunkSize), max(Self.minimumCheckpointSpacing, size / Self.targetCheckpointCount)
        )
        self.cache = cache
        self.handle = handle
        self.detection = detection
    }

    deinit {
        try? handle?.close()
        cache?.removeAll(forSnapshot: snapshotID)
    }

    public var encoding: TextEncodingKind { detection.encoding }
    public var contentRange: Range<UInt64> { UInt64(detection.bomLength)..<fileSize }

    // A bounded CP949 seek may guess the pairing phase until a byte below 0x41.
    public func chunk(at offset: UInt64) throws -> TextChunk {
        try chunk(at: offset, includeLineStarts: true)
    }

    func chunk(at offset: UInt64, includeLineStarts: Bool) throws -> TextChunk {
        try requireOpen()
        guard !contentRange.isEmpty else {
            return try forward(from: (contentRange.lowerBound, true), includeLineStarts: includeLineStarts).chunk
        }
        let requested = min(max(offset, contentRange.lowerBound), fileSize - 1)
        return try forward(from: alignedBoundary(atOrBefore: requested), includeLineStarts: includeLineStarts).chunk
    }

    public func chunk(after chunk: TextChunk) throws -> TextChunk? {
        try self.chunk(after: chunk, mappingOffsets: false)?.chunk
    }

    func chunk(after chunk: TextChunk, mappingOffsets: Bool, includeLineStarts: Bool = true) throws -> ChunkRead? {
        guard let boundary = try nextBoundary(after: chunk) else { return nil }
        let read = try forward(from: boundary, mappingOffsets: mappingOffsets, includeLineStarts: includeLineStarts)
        return (read.chunk, read.offsets)
    }

    private func nextBoundary(after chunk: TextChunk) throws -> Boundary? {
        try requireCurrent(chunk)
        let start = chunk.byteRange.upperBound
        guard start < fileSize else { return nil }
        let isProven = chunk.legacyEndProof == snapshotID || checkpoint(atOrBefore: start) == start
        return (start, isProven)
    }

    // Use a known scalar boundary here: realigning could change the phase of a legacy run.
    public func chunk(startingAt start: UInt64) throws -> TextChunk? {
        try chunk(startingAt: start, mappingOffsets: false)?.chunk
    }

    func chunk(startingAt start: UInt64, mappingOffsets: Bool) throws -> ChunkRead? {
        try requireOpen()
        guard start >= contentRange.lowerBound, start <= fileSize else { throw TextLoadingError.readFailed }
        guard start < fileSize else { return nil }
        var isProven = start == contentRange.lowerBound || checkpoint(atOrBefore: start) == start
        if encoding.hasLegacyMultibyteUnits, !isProven {
            isProven = try TextBoundaries.isLegacySeekAnchor(read(at: start - 1, count: 1)[0], encoding: encoding)
        }
        let read = try forward(from: (start, isProven), mappingOffsets: mappingOffsets)
        return (read.chunk, read.offsets)
    }

    func sourceBOM() throws -> [UInt8] {
        try read(at: 0, count: detection.bomLength)
    }

    func chunkWithSourceBytes(
        after chunk: TextChunk?, includeLineStarts: Bool = true
    ) throws -> (chunk: TextChunk, sourceBytes: ArraySlice<UInt8>)? {
        let boundary: Boundary?
        if let chunk {
            boundary = try nextBoundary(after: chunk)
        } else {
            try requireOpen()
            boundary = (contentRange.lowerBound, true)
        }
        guard let boundary, boundary.offset < fileSize else { return nil }
        let read = try forward(from: boundary, includingSourceBytes: true, includeLineStarts: includeLineStarts)
        return (read.chunk, read.sourceBytes)
    }

    func sourceByteOffsets(in chunk: TextChunk) throws -> [UInt64] {
        try requireCurrent(chunk)
        let bytes = try read(at: chunk.byteRange.lowerBound, count: chunk.byteRange.count)
        return try chunk.utf16ByteOffsets(sourceBytes: bytes)
    }

    func sourceScalarWidths(in chunk: TextChunk) throws -> [UInt8] {
        try requireCurrent(chunk)
        let bytes = try read(at: chunk.byteRange.lowerBound, count: Int(chunk.byteRange.count))
        var widths: [UInt8] = []
        var index = 0
        while index < bytes.count {
            let width = TextBoundaries.width(chunk.encoding, in: bytes, at: index)
            widths.append(UInt8(width))
            index += width
        }
        return widths
    }

    public func chunk(before chunk: TextChunk) throws -> TextChunk? {
        try requireCurrent(chunk)
        let start = chunk.byteRange.lowerBound
        let end = chunk.needsStartAlignment ? try alignedBoundary(atOrBefore: start, requireProof: true).offset : start
        return try self.chunk(endingAt: end)
    }

    // `end` must be a known scalar boundary, not an arbitrary file byte.
    public func chunk(endingAt end: UInt64) throws -> TextChunk? {
        try requireOpen()
        let contentStart = contentRange.lowerBound
        guard end >= contentStart, end <= fileSize else { throw TextLoadingError.readFailed }
        guard end > contentStart else { return nil }
        let target = end - min(UInt64(chunkSize), end - contentStart)
        var start = try alignedBoundary(atOrBefore: target, requireProof: true).offset
        if start < target {
            let peek = try read(at: start, count: Int(min(4, end - start)))
            let next = start + UInt64(TextBoundaries.width(encoding, in: peek, at: 0))
            if next < end { start = next }
        }
        let range = start..<end
        let key = cacheKey(.exact(range))
        if let key, let hit = cache?.chunk(for: key) { return hit }
        let bytes = try read(at: start, count: Int(end - start))
        return try decoded(bytes[...], in: range, key: key)
    }

    func preservedBreakBefore(_ end: UInt64) throws -> Bool {
        try requireOpen()
        let start = contentRange.lowerBound
        guard end >= start, end <= fileSize else { throw TextLoadingError.readFailed }
        guard end > start else { return true }
        let width: Int
        switch encoding {
        case .utf8, .windows1252: width = 1
        case .utf16LE, .utf16BE: width = 2
        case .utf32LE, .utf32BE: width = 4
        case .cp949, .shiftJIS, .eucJP, .gb18030, .big5: width = 0
        }
        let distance = end - start
        let canProbe = width > 0 && distance.isMultiple(of: UInt64(width))
        let previous: UInt32
        if canProbe {
            let count = encoding == .utf8 ? Int(min(distance, 3)) : width
            previous = try paragraphProbeUnit(at: end - UInt64(count), count: count)
        } else {
            guard let last = try chunk(endingAt: end)?.text.utf16.last else { return true }
            previous = UInt32(last)
        }
        switch previous {
        case 0x0A, 0x2029: return true
        case 0x0D:
            if canProbe, fileSize - end >= UInt64(width) {
                return try paragraphProbeUnit(at: end, count: width) != 0x0A
            }
            return try chunk(startingAt: end)?.text.utf16.first != 0x0A
        default: return false
        }
    }

    private func paragraphProbeUnit(at offset: UInt64, count: Int) throws -> UInt32 {
        let bytes = try read(at: offset, count: count)
        switch encoding {
        case .utf8:
            if count == 3, bytes[0] == 0xE2, bytes[1] == 0x80, bytes[2] == 0xA9 { return 0x2029 }
            return UInt32(bytes[count - 1])
        case .windows1252:
            return UInt32(bytes[0])
        case .utf16LE, .utf16BE:
            return UInt32(TextBoundaries.utf16Unit(bytes, at: 0, littleEndian: encoding == .utf16LE))
        case .utf32LE, .utf32BE:
            let unit = bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            return encoding == .utf32LE ? UInt32(littleEndian: unit) : UInt32(bigEndian: unit)
        default:
            preconditionFailure("Expected a directly readable encoding")
        }
    }

    public func setEncodingOverride(_ kind: TextEncodingKind?) throws {
        let handle = try requireOpen()
        detection = try Self.probe(handle, size: fileSize, encodingOverride: kind)
        checkpoints.removeAll()
        cache?.removeAll(forSnapshot: snapshotID)
    }

    public func close() {
        try? handle?.close()
        handle = nil
        checkpoints.removeAll()
        cache?.removeAll(forSnapshot: snapshotID)
    }

    @discardableResult
    private func requireOpen() throws -> FileHandle {
        try Task.checkCancellation()
        guard let handle else { throw TextLoadingError.fileUnavailable }
        return handle
    }

    private func requireCurrent(_ chunk: TextChunk) throws {
        try requireOpen()
        guard chunk.snapshotID == snapshotID, chunk.encoding == encoding, chunk.byteRange.lowerBound >= contentRange.lowerBound,
              chunk.byteRange.upperBound <= fileSize else { throw TextLoadingError.readFailed }
    }

    private func forward(
        from boundary: Boundary, mappingOffsets: Bool = false, includingSourceBytes: Bool = false,
        includeLineStarts: Bool = true
    ) throws -> ForwardRead {
        let start = boundary.offset
        let key = includingSourceBytes ? nil : cacheKey(.forward(start: start, chunkSize: chunkSize))
        if let key, var hit = cache?.chunk(for: key) {
            if encoding.hasLegacyMultibyteUnits && boundary.isProven,
               hit.legacyEndProof != snapshotID || hit.needsStartAlignment {
                hit.legacyEndProof = snapshotID
                hit.needsStartAlignment = false
                cache?.insert(hit, for: key)
            }
            if hit.legacyEndProof == snapshotID { recordCheckpoint(hit.byteRange.upperBound) }
            return (hit, mappingOffsets ? try sourceByteOffsets(in: hit) : [], [])
        }
        let target = Int(min(UInt64(chunkSize), fileSize - start))
        let count = target + Int(min(3, fileSize - start - UInt64(target)))
        let bytes = try read(at: start, count: count)
        var end = encoding == .utf8
            ? Self.utf8Boundary(in: bytes, atOrBefore: target)
            : Self.lastBoundary(in: bytes, encoding: encoding, from: 0, atOrBefore: target)
        if end == 0 && !bytes.isEmpty {
            end = TextBoundaries.width(encoding, in: bytes, at: 0)
        }
        let range = start..<(start + UInt64(end))
        let payload = bytes.prefix(end)
        let isProven = encoding.hasLegacyMultibyteUnits && (boundary.isProven
            || payload.contains { TextBoundaries.isLegacySeekAnchor($0, encoding: encoding) })
        let chunk = try decoded(
            payload, in: range, key: key, includeLineStarts: includeLineStarts, legacyEndProof: isProven ? snapshotID : nil,
            needsStartAlignment: encoding == .cp949 && !boundary.isProven
        )
        if isProven { recordCheckpoint(range.upperBound) }
        return (chunk, mappingOffsets ? try chunk.utf16ByteOffsets(sourceBytes: payload) : [], includingSourceBytes ? payload : [])
    }

    private func decoded(
        _ bytes: ArraySlice<UInt8>, in range: Range<UInt64>, key: TextChunkCache.Key?, includeLineStarts: Bool = true,
        legacyEndProof: UUID? = nil, needsStartAlignment: Bool = false
    ) throws -> TextChunk {
        try Task.checkCancellation()
        let text = try TextDecoder.decode(bytes, as: encoding)
        let lineStarts = includeLineStarts || key != nil
            ? TextLineStart.collect(in: bytes, decoded: text, encoding: encoding, startingAt: range.lowerBound)
            : []
        try Task.checkCancellation()
        let chunk = TextChunk(
            byteRange: range, text: text, encoding: encoding, lineStarts: lineStarts,
            legacyEndProof: legacyEndProof, snapshotID: snapshotID, needsStartAlignment: needsStartAlignment
        )
        if let key { cache?.insert(chunk, for: key) }
        return chunk
    }

    private func cacheKey(_ span: TextChunkCache.Key.Span) -> TextChunkCache.Key? {
        guard cache != nil else { return nil }
        return TextChunkCache.Key(snapshotID: snapshotID, url: fileURL.standardizedFileURL, encoding: encoding, span: span)
    }

    private func alignedBoundary(atOrBefore offset: UInt64, requireProof: Bool = false) throws -> Boundary {
        let start = contentRange.lowerBound
        if offset == start { return (start, true) }
        switch encoding {
        case .utf8:
            let first = offset - min(3, offset - start)
            let bytes = try read(at: first, count: Int(min(7, fileSize - first)))
            return (first + UInt64(Self.utf8Boundary(in: bytes, atOrBefore: Int(offset - first))), true)
        case .utf16LE, .utf16BE:
            let aligned = offset - (offset - start) % 2
            if aligned - start >= 2 && fileSize - aligned >= 2 {
                let bytes = try read(at: aligned - 2, count: 4)
                let littleEndian = encoding == .utf16LE
                if TextBoundaries.isHighSurrogate(TextBoundaries.utf16Unit(bytes, at: 0, littleEndian: littleEndian)),
                   TextBoundaries.isLowSurrogate(TextBoundaries.utf16Unit(bytes, at: 2, littleEndian: littleEndian)) {
                    return (aligned - 2, true)
                }
            }
            return (aligned, true)
        case .utf32LE, .utf32BE:
            return (offset - (offset - start) % 4, true)
        case .windows1252:
            return (offset, true)
        case .cp949, .shiftJIS, .eucJP, .gb18030, .big5:
            return try legacyBoundary(atOrBefore: offset, requireProof: requireProof)
        }
    }

    private func legacyBoundary(atOrBefore offset: UInt64, requireProof: Bool) throws -> Boundary {
        let contentStart = contentRange.lowerBound
        let checkpoint = checkpoint(atOrBefore: offset)
        if checkpoint == offset { return (offset, true) }
        let probeStart = offset - min(offset - contentStart, Self.legacyProbeSize - 1)
        let probeTarget = Int(offset - probeStart)
        let lookahead = Int(min(encoding == .cp949 ? 1 : 3, fileSize - offset))
        let probe = try read(at: probeStart, count: probeTarget + lookahead)
        func isAnchor(_ byte: UInt8) -> Bool { TextBoundaries.isLegacySeekAnchor(byte, encoding: encoding) }
        if let anchor = probe.prefix(probeTarget).lastIndex(where: isAnchor) {
            return (probeStart + UInt64(Self.lastBoundary(
                in: probe, encoding: encoding, from: anchor + 1, atOrBefore: probeTarget)), true)
        }
        if let checkpoint, checkpoint >= probeStart {
            return (probeStart + UInt64(Self.lastBoundary(
                in: probe, encoding: encoding, from: Int(checkpoint - probeStart), atOrBefore: probeTarget)), true)
        }
        if probeStart == contentStart {
            return (probeStart + UInt64(Self.lastBoundary(
                in: probe, encoding: encoding, from: 0, atOrBefore: probeTarget)), true)
        }

        let first = offset - min(offset - contentStart, Self.legacySeekWindow - 1)
        let target = Int(offset - first)
        let prefixCount = Int(probeStart - first)
        let bytes = try read(at: first, count: prefixCount, followedBy: probe)
        if let anchor = bytes.prefix(prefixCount).lastIndex(where: isAnchor) {
            return (first + UInt64(Self.lastBoundary(
                in: bytes, encoding: encoding, from: anchor + 1, atOrBefore: target)), true)
        }
        if let checkpoint, checkpoint >= first {
            return (first + UInt64(Self.lastBoundary(
                in: bytes, encoding: encoding, from: Int(checkpoint - first), atOrBefore: target)), true)
        }
        if first == contentStart {
            return (first + UInt64(Self.lastBoundary(in: bytes, encoding: encoding, from: 0, atOrBefore: target)), true)
        }
        if requireProof || encoding != .cp949 {
            var position = checkpoint ?? contentStart
            while position < offset {
                let remaining = offset - position
                let count = min(UInt64(Self.defaultChunkSize), remaining)
                let block = try read(at: position, count: Int(min(count + 3, fileSize - position)))
                let advance = Self.lastBoundary(in: block, encoding: encoding, from: 0, atOrBefore: Int(count))
                position += UInt64(advance)
                recordCheckpoint(position)
                if count == remaining { break }
            }
            return (position, true)
        }
        let unshifted = Self.cp949Scan(bytes, from: 0, through: target)
        let shifted = Self.cp949Scan(bytes, from: 1, through: target)
        let best = shifted.invalid < unshifted.invalid ? shifted : unshifted
        return (first + UInt64(best.boundary), false)
    }

    private func checkpointUpperBound(_ offset: UInt64) -> Int {
        var low = 0
        var high = checkpoints.count
        while low < high {
            let mid = low + (high - low) / 2
            if checkpoints[mid] <= offset { low = mid + 1 } else { high = mid }
        }
        return low
    }

    private func checkpoint(atOrBefore offset: UInt64) -> UInt64? {
        let index = checkpointUpperBound(offset)
        return index == 0 ? nil : checkpoints[index - 1]
    }

    private func recordCheckpoint(_ offset: UInt64) {
        guard encoding.hasLegacyMultibyteUnits, offset < fileSize else { return }
        let index = checkpointUpperBound(offset)
        if index > 0, offset - checkpoints[index - 1] < checkpointSpacing { return }
        if index < checkpoints.count, checkpoints[index] - offset < checkpointSpacing { return }
        checkpoints.insert(offset, at: index)
    }

    private static func cp949Scan(_ bytes: [UInt8], from start: Int, through target: Int)
        -> (boundary: Int, invalid: Int) {
        var index = start
        var invalid = 0
        while index < target {
            let width = TextBoundaries.cp949Width(bytes, at: index)
            guard index + width <= target else { break }
            if width == 1 && bytes[index] >= 0x80 { invalid += 1 }
            index += width
        }
        return (index, invalid)
    }

    private static func utf8Boundary(in bytes: [UInt8], atOrBefore target: Int) -> Int {
        // Only a lead in the preceding three bytes can straddle the target.
        guard target < bytes.count else { return target }
        for i in (max(0, target - 3)..<target).reversed() {
            if i + TextBoundaries.utf8(bytes, at: i).width > target { return i }
        }
        return target
    }

    private static func lastBoundary(
        in bytes: [UInt8], encoding: TextEncodingKind, from start: Int, atOrBefore target: Int
    ) -> Int {
        bytes.withUnsafeBufferPointer { bytes in
            var index = start
            if encoding.hasLegacyMultibyteUnits {
                var anchor = target - 1
                while anchor >= start, !TextBoundaries.isLegacySeekAnchor(bytes[anchor], encoding: encoding) { anchor -= 1 }
                if anchor >= start { index = anchor + 1 }
            }
            while index < target {
                let next = index + TextBoundaries.width(encoding, in: bytes, at: index)
                guard next <= target else { break }
                index = next
            }
            return index
        }
    }

    private func read(at offset: UInt64, count: Int, followedBy suffix: [UInt8] = []) throws -> [UInt8] {
        let bytes = try Self.read(requireOpen(), at: offset, count: count, followedBy: suffix)
        bytesRead &+= UInt64(count)
        return bytes
    }

    private static func probe(
        _ handle: FileHandle, size: UInt64, encodingOverride: TextEncodingKind?
    ) throws -> TextEncodingDetection {
        var probe = TextEncodingProbe(encodingOverride: encodingOverride)
        let limit = min(size, UInt64(TextEncodingProbe.sampleLimit))
        var offset: UInt64 = 0
        repeat {
            let count = Int(min(offset == 0 ? 4 : 4096, limit - offset))
            let bytes = try read(handle, at: offset, count: count)
            offset += UInt64(bytes.count)
            if let detection = probe.append(bytes, isAtEnd: offset == size) { return detection }
        } while offset < limit
        throw TextLoadingError.readFailed
    }

    static func readUTF8(_ handle: FileHandle, at offset: Int, count: Int) throws -> String? {
        let bytes = try read(handle, at: UInt64(offset), count: count)
        return String(bytes: bytes, encoding: .utf8)
    }

    private static func read(
        _ handle: FileHandle, at offset: UInt64, count: Int, followedBy suffix: [UInt8] = []
    ) throws -> [UInt8] {
        try Task.checkCancellation()
        guard count > 0 else { return suffix }
        return try [UInt8](unsafeUninitializedCapacity: count + suffix.count) { buffer, initialized in
            let start = buffer.baseAddress!
            while initialized < count {
                try Task.checkCancellation()
                let received = pread(
                    handle.fileDescriptor, start + initialized, min(defaultChunkSize, count - initialized),
                    off_t(offset + UInt64(initialized))
                )
                if received > 0 {
                    initialized += received
                } else if received < 0, errno == EINTR {
                    continue
                }
                try Task.checkCancellation()
                guard received > 0 else { throw TextLoadingError.readFailed }
            }
            if !suffix.isEmpty {
                suffix.withUnsafeBufferPointer {
                    (start + initialized).initialize(from: $0.baseAddress!, count: $0.count)
                }
                initialized += suffix.count
            }
        }
    }
}
