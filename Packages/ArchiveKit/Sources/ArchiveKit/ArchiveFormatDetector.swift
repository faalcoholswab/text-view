import Foundation

public enum ArchiveFormat: Sendable, Hashable {
    case zip, rar4, rar5, sevenZip
}

public enum ArchiveFormatError: Error, Equatable, Sendable {
    /// `nil` means the signature is unknown; otherwise the detected format has no usable codec.
    case unsupportedFormat(ArchiveFormat?)
}

public enum ArchiveFormatDetector {
    public static func detect(prefix: Data) -> ArchiveFormat? {
        if prefix.starts(with: [0x52, 0x61, 0x72, 0x21, 0x1a, 0x07, 0x00]) { return .rar4 }
        if prefix.starts(with: [0x52, 0x61, 0x72, 0x21, 0x1a, 0x07, 0x01, 0x00]) { return .rar5 }
        if prefix.starts(with: [0x37, 0x7a, 0xbc, 0xaf, 0x27, 0x1c]) { return .sevenZip }
        if prefix.starts(with: [0x50, 0x4b, 0x03, 0x04]) || // Local file header
            prefix.starts(with: [0x50, 0x4b, 0x05, 0x06]) || // Empty ZIP
            prefix.starts(with: [0x50, 0x4b, 0x06, 0x06]) || // Empty ZIP64
            prefix.starts(with: [0x50, 0x4b, 0x07, 0x08]) || // Split marker (identified, not necessarily readable)
            prefix.starts(with: [0x50, 0x4b, 0x30, 0x30]) {
            return .zip
        }
        return nil
    }

    public static func detect(fileURL: URL) throws -> ArchiveFormat? {
        try detect(source: makeFileSource(fileURL))
    }

    public static func detect(source: any RandomAccessByteSource) throws -> ArchiveFormat? {
        try Task.checkCancellation()
        let length = Int(min(source.byteCount, 8))
        do {
            let prefix = try ZipInput(source).read(at: 0, count: length, before: source.byteCount)
            let format = detect(prefix: prefix)
            if format == .zip, source.byteCount < UInt64(ZipDirectory.endRecordLength) { return nil }
            return format
        } catch ZipFileError.shortRead {
            throw ArchiveOpenError.corruptedArchive
        } catch ZipFileError.unreadable {
            throw ArchiveOpenError.unreadableFile
        }
    }

    static func makeFileSource(_ url: URL) throws -> ZipFile {
        do { return try ZipFile(url: url) }
        catch { throw ArchiveOpenError.unreadableFile }
    }

    /// Classify an already identified ZIP without opening chapters or comic pages.
    public static func isEPUB(fileURL: URL) throws -> Bool {
        let zip = try ZipArchiveReader(fileURL: fileURL, limits: .comicBook)
        let index = try EPUBArchiveIndex(archive: zip)
        let hasContainer = index.existingPath("META-INF/container.xml") != nil
        guard let marker = try zip.listEntries().first(where: { $0.kind == .file && $0.path == "mimetype" }),
              zip.isStoredEntry(id: marker.id) else {
            return hasContainer
        }
        let epubType = "application/epub+zip"
        if !hasContainer {
            return (try? zip.matchesStoredEntry(id: marker.id, bytes: Data(epubType.utf8))) ?? false
        }
        // A bare media type has at most 127 bytes per component plus the slash.
        guard let bytes = try? zip.readEntry(id: marker.id, maxOutputBytes: 255) else { return true }
        let mediaType = String(decoding: bytes, as: UTF8.self)
            .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)[0]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let bareType = #"\A[A-Za-z0-9][A-Za-z0-9!#$&^_.+-]{0,126}/[A-Za-z0-9][A-Za-z0-9!#$&^_.+-]{0,126}\z"#
        return mediaType.lowercased() == epubType || mediaType.range(of: bareType, options: .regularExpression) == nil
    }
}

/// Checks directory counts before a native reader can allocate its index.
public enum SevenZipHeaderPreflight {
    public struct CapturedRange: Sendable {
        public let offset: UInt64
        public let bytes: [UInt8]
    }

    /// Serves the validated header bytes and reads only the gaps from the original source.
    public struct Capture: RandomAccessByteSource {
        /// Disjoint ranges in ascending file-offset order.
        public let ranges: [CapturedRange]
        public let byteCount: UInt64
        public let limits: ArchiveOpenLimits
        fileprivate let source: any RandomAccessByteSource

        public func read(at offset: UInt64, count: Int) throws -> Data {
            guard count >= 0, offset <= byteCount, UInt64(count) <= byteCount - offset else {
                throw ArchiveOpenError.corruptedArchive
            }
            let end = offset + UInt64(count)
            var position = offset
            var bytes = Data()
            for region in ranges {
                let lower = max(offset, region.offset)
                let upper = min(end, region.offset + UInt64(region.bytes.count))
                guard lower < upper else { continue }
                if position < lower {
                    bytes.append(try readGap(at: position, count: Int(lower - position)))
                }
                bytes.append(contentsOf: region.bytes[Int(lower - region.offset)..<Int(upper - region.offset)])
                position = upper
            }
            if position < end {
                let tail = try readGap(at: position, count: Int(end - position))
                if bytes.isEmpty { return tail }
                bytes.append(tail)
            }
            return bytes
        }

        private func readGap(at offset: UInt64, count: Int) throws -> Data {
            let bytes = try source.read(at: offset, count: count)
            guard bytes.count == count else { throw ArchiveOpenError.corruptedArchive }
            return bytes
        }
    }

    public static func validate(source: any RandomAccessByteSource, limits: ArchiveOpenLimits) throws {
        _ = try capture(source: source, limits: limits)
    }

    public static func capture(source: any RandomAccessByteSource, limits: ArchiveOpenLimits) throws -> Capture {
        let input = ZipInput(source)
        do {
            let ranges = try validate(input, limits: limits)
            return Capture(ranges: ranges, byteCount: input.byteCount, limits: limits, source: source)
        } catch ZipFileError.shortRead {
            throw ArchiveOpenError.corruptedArchive
        } catch ZipFileError.unreadable {
            throw ArchiveOpenError.unreadableFile
        }
    }

    private static func validate(_ input: ZipInput, limits: ArchiveOpenLimits) throws -> [CapturedRange] {
        try Task.checkCancellation()
        let startSize: UInt64 = 32
        let start = try input.readBytes(at: 0, count: Int(startSize), before: input.byteCount)
        guard ArchiveFormatDetector.detect(prefix: Data(start)) == .sevenZip,
              start[6] == 0, crc(start[12..<32]) == start.zipUInt32(at: 8) else {
            throw ArchiveOpenError.corruptedArchive
        }
        let offset = start.zipUInt64(at: 12)
        let size = start.zipUInt64(at: 20)
        let afterStart = input.byteCount - startSize
        guard offset <= afterStart, size <= afterStart - offset else { throw ArchiveOpenError.corruptedArchive }
        // Metadata has its own budget, including for archives with no logical file data.
        let absoluteCap: UInt64 = 16 * 1_024 * 1_024
        let overhead = 64 * 1_024 + min(limits.maxEntryCount, absoluteCap / 64) * 64
        let headerCap = min(absoluteCap, overhead + min(absoluteCap, limits.maxIndexNameBytes))
        try checkSize(size, limit: headerCap)
        var ranges = [CapturedRange(offset: 0, bytes: start)]
        if size == 0 {
            guard offset == 0, start.zipUInt32(at: 28) == 0 else { throw ArchiveOpenError.corruptedArchive }
            return ranges
        }
        let nextStart = startSize + offset
        let kind = try input.readBytes(at: nextStart, count: 1, before: input.byteCount)[0]
        if kind == 0x17 { try checkSize(size, limit: 64 * 1_024) }
        let next = try input.readBytes(at: nextStart, count: Int(size), before: input.byteCount)
        guard next[0] == kind, crc(next[...]) == start.zipUInt32(at: 28) else {
            throw ArchiveOpenError.corruptedArchive
        }
        var cursor = Header(bytes: next)
        switch try cursor.byte() {
        case 0x01:
            try cursor.plainHeader(packedRegion: offset, limits: limits)
        case 0x17:
            let packedCap = min(headerCap, 4 * 1_024 * 1_024)
            let streams = try cursor.streams(
                packedRegion: offset, entryLimit: limits.maxEntryCount, encodedCaps: (packedCap, headerCap)
            )
            guard let coder = streams.coder else { throw ArchiveOpenError.corruptedArchive }
            if case .copy = coder, streams.packedBytes != streams.unpackedBytes {
                throw ArchiveOpenError.corruptedArchive
            }
            let packedStart = startSize + streams.packOffset
            let packed = try input.readBytes(at: packedStart, count: Int(streams.packedBytes), before: nextStart)
            if let expected = streams.packCRC, crc(packed[...]) != expected {
                throw ArchiveOpenError.corruptedArchive
            }
            let raw = try coder.decode(packed, count: Int(streams.unpackedBytes))
            if let expected = streams.unpackedCRC, crc(raw[...]) != expected {
                throw ArchiveOpenError.corruptedArchive
            }
            var decoded = Header(bytes: raw)
            guard try decoded.byte() == 0x01 else { throw ArchiveOpenError.corruptedArchive }
            try decoded.plainHeader(packedRegion: streams.packOffset, limits: limits)
            ranges.append(CapturedRange(offset: packedStart, bytes: packed))
        default:
            throw ArchiveOpenError.corruptedArchive
        }
        ranges.append(CapturedRange(offset: nextStart, bytes: next))
        return ranges
    }

    private static func crc(_ bytes: ArraySlice<UInt8>) -> UInt32 {
        bytes.withUnsafeBufferPointer { UInt32(zipCRC32(0, $0)) }
    }

    private static func checkSize(_ size: UInt64, limit: UInt64) throws {
        guard size <= limit else { throw ArchiveOpenError.indexNameByteLimitExceeded(limit: limit) }
    }

    private enum MetadataCoder {
        case copy
        case lzma(properties: UInt8, dictionary: Int)
        case lzma2(dictionary: Int)

        func decode(_ packed: [UInt8], count: Int) throws -> [UInt8] {
            switch self {
            case .copy:
                return packed
            case .lzma(let properties, let dictionary):
                var decoder = LZMAHeaderDecoder(count: count, dictionary: dictionary)
                try decoder.reset(properties: properties)
                try decoder.decodeChunk(packed[...], end: count, allowsEndMarker: true)
                return decoder.output
            case .lzma2(let dictionary):
                var decoder = LZMAHeaderDecoder(count: count, dictionary: dictionary)
                try decoder.decodeLZMA2(packed[...])
                return decoder.output
            }
        }
    }

    private struct Header {
        let bytes: [UInt8]
        private var position = 0
        private var tag: UInt8? { position < bytes.count ? bytes[position] : nil }

        init(bytes: [UInt8]) { self.bytes = bytes }

        mutating func byte() throws -> UInt8 {
            guard let tag else { throw ArchiveOpenError.corruptedArchive }
            position += 1
            return tag
        }

        mutating func number() throws -> UInt64 {
            let first = try byte()
            var mask: UInt8 = 0x80
            var value: UInt64 = 0
            for i in 0..<8 {
                if first & mask == 0 { return value | (UInt64(first & (mask - 1)) << (8 * i)) }
                value |= UInt64(try byte()) << (8 * i)
                mask >>= 1
            }
            return value
        }

        private mutating func take(_ count: UInt64) throws -> ArraySlice<UInt8> {
            guard count <= UInt64(bytes.count - position) else { throw ArchiveOpenError.corruptedArchive }
            let start = position
            position += Int(count)
            return bytes[start..<position]
        }

        private mutating func expect(_ expected: UInt8) throws {
            guard try byte() == expected else { throw ArchiveOpenError.corruptedArchive }
        }

        private func checkCount(_ count: UInt64, limit: UInt64) throws {
            guard count <= limit else { throw ArchiveOpenError.entryCountLimitExceeded(limit: limit) }
            guard Int(exactly: count) != nil else { throw ArchiveOpenError.corruptedArchive }
        }

        mutating func plainHeader(packedRegion: UInt64, limits: ArchiveOpenLimits) throws {
            if tag == 0x02 {
                _ = try byte()
                while try byte() != 0 {
                    try Task.checkCancellation()
                    // The pinned native parser does not consume ArchiveProperties payloads.
                    // Reject nonempty properties rather than let the parsers disagree.
                    guard try number() == 0 else { throw ArchiveOpenError.unsupportedArchive }
                }
            }
            if tag == 0x03 { throw ArchiveOpenError.unsupportedArchive } // Not handled by the pinned codec.
            if tag == 0x04 {
                _ = try byte()
                _ = try streams(packedRegion: packedRegion, entryLimit: limits.maxEntryCount)
            }
            if try byte() == 0x00 { return }
            guard bytes[position - 1] == 0x05 else { throw ArchiveOpenError.corruptedArchive }
            try checkCount(try number(), limit: limits.maxEntryCount)
        }

        private struct Folder {
            let outputs: UInt64
            var hasDigest = false
        }

        mutating func streams(
            packedRegion: UInt64, entryLimit: UInt64, encodedCaps: (packed: UInt64, unpacked: UInt64)? = nil
        ) throws -> (packOffset: UInt64, packedBytes: UInt64, unpackedBytes: UInt64, coder: MetadataCoder?,
                     packCRC: UInt32?, unpackedCRC: UInt32?) {
            let encoded = encodedCaps != nil
            var packOffset: UInt64 = 0
            var packedBytes: UInt64 = 0
            var unpackedBytes: UInt64 = 0
            var coder: MetadataCoder?
            var packCRC: UInt32?
            var unpackedCRC: UInt32?
            if tag == 0x06 {
                _ = try byte()
                packOffset = try number()
                guard packOffset <= packedRegion else { throw ArchiveOpenError.corruptedArchive }
                let count = try number()
                if encoded, count != 1 { throw ArchiveOpenError.unsupportedArchive }
                if !encoded { try checkCount(count, limit: min(entryLimit, UInt64.max / 4) * 4) }
                try expect(0x09)
                for _ in 0..<count {
                    try Task.checkCancellation()
                    let size = try number()
                    guard size <= packedRegion - packOffset - packedBytes else { throw ArchiveOpenError.corruptedArchive }
                    packedBytes += size
                }
                if let encodedCaps { try checkSize(packedBytes, limit: encodedCaps.packed) }
                if tag == 0x0a {
                    _ = try byte()
                    let digest = try digests(count)
                    if encoded, !digest.values.isEmpty { packCRC = digest.values.zipUInt32(at: 0) }
                }
                try expect(0x00)
            }
            var folders: [Folder] = []
            if tag == 0x07 {
                _ = try byte()
                try expect(0x0b)
                let count = try number()
                if encoded, count != 1 { throw ArchiveOpenError.unsupportedArchive }
                if !encoded { try checkCount(count, limit: entryLimit) }
                guard try byte() == 0 else { throw ArchiveOpenError.unsupportedArchive }
                for _ in 0..<count {
                    try Task.checkCancellation()
                    let coderCount = try number()
                    guard (1...4).contains(coderCount) else { throw ArchiveOpenError.unsupportedArchive }
                    var inputs: UInt64 = 0
                    var outputs: UInt64 = 0
                    for _ in 0..<coderCount {
                        let flags = try byte()
                        guard flags & 0xc0 == 0, flags & 0x0f != 0 else { throw ArchiveOpenError.unsupportedArchive }
                        let method = try take(UInt64(flags & 0x0f))
                        if method.elementsEqual([0x06, 0xf1, 0x07, 0x01]) { throw ArchiveOpenError.encryptedArchive }
                        let ins = flags & 0x10 == 0 ? 1 : try number()
                        let outs = flags & 0x10 == 0 ? 1 : try number()
                        guard (1...4).contains(ins), (1...4).contains(outs) else { throw ArchiveOpenError.unsupportedArchive }
                        inputs += ins
                        outputs += outs
                        let properties = try take(flags & 0x20 == 0 ? 0 : number())
                        if encoded {
                            guard coderCount == 1, inputs == 1, outputs == 1 else { throw ArchiveOpenError.unsupportedArchive }
                            coder = try metadataCoder(method, properties: properties)
                        }
                    }
                    let bindings = outputs - 1
                    guard inputs > bindings else { throw ArchiveOpenError.corruptedArchive }
                    for _ in 0..<bindings {
                        guard try number() < inputs, try number() < outputs else { throw ArchiveOpenError.corruptedArchive }
                    }
                    if inputs - bindings > 1 {
                        for _ in 0..<(inputs - bindings) {
                            guard try number() < inputs else { throw ArchiveOpenError.corruptedArchive }
                        }
                    }
                    folders.append(Folder(outputs: outputs))
                }
                try expect(0x0c)
                for folder in folders {
                    try Task.checkCancellation()
                    for _ in 0..<folder.outputs {
                        let size = try number()
                        if let encodedCaps {
                            try checkSize(size, limit: encodedCaps.unpacked)
                            unpackedBytes = size // Exactly one encoded-header coder output.
                        }
                    }
                }
                if tag == 0x0a {
                    _ = try byte()
                    let digest = try digests(count)
                    if encoded, !digest.values.isEmpty { unpackedCRC = digest.values.zipUInt32(at: 0) }
                    let defined = digest.bitmap
                    let bits = defined?.startIndex ?? 0
                    for i in folders.indices {
                        folders[i].hasDigest = defined.map { $0[bits + i / 8] & (0x80 >> (i % 8)) != 0 } ?? true
                    }
                }
                try expect(0x00)
            }
            if encoded, (packedBytes == 0 || unpackedBytes == 0 || folders.count != 1) {
                throw ArchiveOpenError.corruptedArchive
            }
            if tag == 0x08 {
                _ = try byte()
                var streamCount: UInt64 = 0
                var sizes: UInt64 = 0
                var neededDigests: UInt64 = 0
                let explicitCounts = tag == 0x0d
                if explicitCounts { _ = try byte() }
                let cap = encoded ? 1 : entryLimit
                for folder in folders {
                    try Task.checkCancellation()
                    let count: UInt64 = explicitCounts ? try number() : 1
                    guard count <= cap - streamCount else { throw ArchiveOpenError.entryCountLimitExceeded(limit: cap) }
                    streamCount += count
                    if count > 0 { sizes += count - 1 }
                    if count != 1 || !folder.hasDigest { neededDigests += count }
                }
                if encoded, streamCount != 1 { throw ArchiveOpenError.unsupportedArchive }
                if tag == 0x09 {
                    _ = try byte()
                    for _ in 0..<sizes {
                        try Task.checkCancellation()
                        _ = try number()
                    }
                } else if sizes != 0 {
                    throw ArchiveOpenError.corruptedArchive
                }
                if tag == 0x0a {
                    _ = try byte()
                    let digest = try digests(neededDigests)
                    if encoded, !digest.values.isEmpty { unpackedCRC = digest.values.zipUInt32(at: 0) }
                }
                try expect(0x00)
            }
            try expect(0x00)
            return (packOffset, packedBytes, unpackedBytes, coder, packCRC, unpackedCRC)
        }

        private mutating func digests(_ count: UInt64) throws -> (bitmap: ArraySlice<UInt8>?, values: ArraySlice<UInt8>) {
            let flags = try byte()
            let bits = flags == 0 ? try take(count / 8 + (count % 8 == 0 ? 0 : 1)) : nil
            var defined = count
            if let bits {
                defined = 0
                for (i, byte) in bits.enumerated() {
                    let validBits = Int(min(8, count - UInt64(i) * 8))
                    defined += UInt64((byte >> (8 - validBits)).nonzeroBitCount)
                }
            }
            guard defined <= UInt64(bytes.count - position) / 4 else { throw ArchiveOpenError.corruptedArchive }
            return (bits, try take(defined * 4))
        }

        private func metadataCoder(_ method: ArraySlice<UInt8>, properties: ArraySlice<UInt8>) throws -> MetadataCoder {
            if method.elementsEqual([0x00]), properties.isEmpty { return .copy }
            let dictionaryCap: UInt64 = 64 * 1_024 * 1_024
            if method.elementsEqual([0x03, 0x01, 0x01]), properties.count == 5 {
                let dictionary = UInt64(properties.zipUInt32(at: 1))
                try checkSize(dictionary, limit: dictionaryCap)
                return .lzma(properties: properties[properties.startIndex], dictionary: max(4_096, Int(dictionary)))
            }
            if method.elementsEqual([0x21]), properties.count == 1, let code = properties.first, code <= 40 {
                let dictionary = code == 40 ? UInt64(UInt32.max) : UInt64(2 | (code & 1)) << (Int(code / 2) + 11)
                try checkSize(dictionary, limit: dictionaryCap)
                return .lzma2(dictionary: Int(dictionary))
            }
            throw ArchiveOpenError.unsupportedArchive
        }
    }
}

// 7z supplies raw LZMA streams and separate coder properties. The directory
// output doubles as the history window, so no dictionary-sized allocation is needed.
private struct LZMAHeaderDecoder {
    let count: Int
    let dictionary: Int
    private(set) var output: [UInt8] = []
    private var dictionaryStart = 0
    private var properties: UInt8?
    private var literalBits = 0
    private var literalPositionMask = 0
    private var positionMask = 0
    private var state = 0
    private var distances = [1, 1, 1, 1]
    private var generation = 0

    private var isMatch = LZMAModel(12 * 16)
    private var isRep = LZMAModel(12)
    private var repG0 = LZMAModel(12)
    private var repG1 = LZMAModel(12)
    private var repG2 = LZMAModel(12)
    private var shortRep = LZMAModel(12 * 16)
    private var literals = LZMAModel(0x300 * 16)
    private var matchLength = LZMAModel(LZMARangeDecoder.lengthModelSize)
    private var repLength = LZMAModel(LZMARangeDecoder.lengthModelSize)
    private var slots = LZMAModel(4 * 64)
    private var distanceBits = LZMAModel(128 - 14)
    private var alignment = LZMAModel(16)

    init(count: Int, dictionary: Int) {
        self.count = count
        self.dictionary = dictionary
        output.reserveCapacity(count)
    }

    mutating func reset(properties: UInt8) throws {
        let value = Int(properties)
        let lc = value % 9
        let lp = value / 9 % 5
        guard value < 9 * 5 * 5, lc + lp <= 4 else { throw ArchiveOpenError.unsupportedArchive }
        self.properties = properties
        literalBits = lc
        literalPositionMask = (1 << lp) - 1
        positionMask = (1 << (value / 45)) - 1
        state = 0
        distances = [1, 1, 1, 1]
        generation += 1
    }

    mutating func decodeLZMA2(_ packed: ArraySlice<UInt8>) throws {
        var input = packed
        var needsDictionaryReset = true
        while let control = input.popFirst() {
            try Task.checkCancellation()
            if control == 0 {
                guard output.count == count, input.isEmpty else { throw ArchiveOpenError.corruptedArchive }
                return
            }
            if control == 1 || control >= 0xe0 {
                dictionaryStart = output.count
                needsDictionaryReset = false
                properties = nil
            }
            guard !needsDictionaryReset, control <= 2 || control >= 0x80,
                  let high = input.popFirst(), let low = input.popFirst() else {
                throw ArchiveOpenError.corruptedArchive
            }
            let size = (control >= 0x80 ? Int(control & 0x1f) << 16 : 0) + (Int(high) << 8) + Int(low) + 1
            guard size <= count - output.count else { throw ArchiveOpenError.corruptedArchive }
            if control <= 2 {
                guard size <= input.count else { throw ArchiveOpenError.corruptedArchive }
                output.append(contentsOf: input.prefix(size))
                input = input.dropFirst(size)
            } else {
                guard let packedHigh = input.popFirst(), let packedLow = input.popFirst() else {
                    throw ArchiveOpenError.corruptedArchive
                }
                let packedSize = (Int(packedHigh) << 8) + Int(packedLow) + 1
                if control >= 0xc0 {
                    guard let value = input.popFirst() else { throw ArchiveOpenError.corruptedArchive }
                    try reset(properties: value)
                } else {
                    guard let properties else { throw ArchiveOpenError.corruptedArchive }
                    if control >= 0xa0 { try reset(properties: properties) }
                }
                guard packedSize <= input.count else { throw ArchiveOpenError.corruptedArchive }
                try decodeChunk(input.prefix(packedSize), end: output.count + size, allowsEndMarker: false)
                input = input.dropFirst(packedSize)
            }
        }
        throw ArchiveOpenError.corruptedArchive
    }

    mutating func decodeChunk(_ bytes: ArraySlice<UInt8>, end: Int, allowsEndMarker: Bool) throws {
        var range = try LZMARangeDecoder(bytes, generation: generation)
        var symbols = 0
        while output.count < end {
            if symbols % 1024 == 0 { try Task.checkCancellation() }
            symbols += 1
            let position = output.count - dictionaryStart
            let posState = position & positionMask
            let index = state * 16 + posState
            if try range.bit(&isMatch, index) == 0 {
                let previous = position == 0 ? 0 : Int(output[output.count - 1])
                let context = ((position & literalPositionMask) << literalBits) | (previous >> (8 - literalBits))
                var symbol = 1
                if state >= 7 {
                    guard distances[0] <= position else { throw ArchiveOpenError.corruptedArchive }
                    var match = Int(output[output.count - distances[0]])
                    while symbol < 0x100 {
                        let predicted = (match >> 7) & 1
                        match <<= 1
                        let bit = try range.bit(&literals, context * 0x300 + (1 + predicted) * 0x100 + symbol)
                        symbol = 2 * symbol + bit
                        if bit != predicted { break }
                    }
                }
                while symbol < 0x100 {
                    symbol = try 2 * symbol + range.bit(&literals, context * 0x300 + symbol)
                }
                output.append(UInt8(symbol - 0x100))
                state = state < 4 ? 0 : (state < 10 ? state - 3 : state - 6)
                continue
            }

            let length: Int
            if try range.bit(&isRep, state) == 0 {
                length = try range.length(&matchLength, posState)
                let distance = try matchDistance(&range, length: length)
                guard distance < UInt64(min(position, dictionary)) else {
                    throw ArchiveOpenError.corruptedArchive
                }
                distances.removeLast()
                distances.insert(Int(distance) + 1, at: 0)
                state = state < 7 ? 7 : 10
            } else if try range.bit(&repG0, state) == 0 {
                if try range.bit(&shortRep, index) == 0 {
                    length = 1
                    state = state < 7 ? 9 : 11
                } else {
                    length = try range.length(&repLength, posState)
                    state = state < 7 ? 8 : 11
                }
            } else {
                var rep = 1
                if try range.bit(&repG1, state) != 0 {
                    rep = try 2 + range.bit(&repG2, state)
                }
                let distance = distances.remove(at: rep)
                distances.insert(distance, at: 0)
                length = try range.length(&repLength, posState)
                state = state < 7 ? 8 : 11
            }
            let distance = distances[0]
            guard distance <= min(position, dictionary), length <= end - output.count else {
                throw ArchiveOpenError.corruptedArchive
            }
            for _ in 0..<length { output.append(output[output.count - distance]) }
        }
        if try range.atEnd() { return }
        // Raw LZMA1 can include an end marker (distance 0xffffffff) after the declared output.
        let posState = (output.count - dictionaryStart) & positionMask
        guard allowsEndMarker, try range.bit(&isMatch, state * 16 + posState) == 1,
              try range.bit(&isRep, state) == 0 else { throw ArchiveOpenError.corruptedArchive }
        let length = try range.length(&matchLength, posState)
        guard try matchDistance(&range, length: length) == UInt64(UInt32.max), try range.atEnd() else {
            throw ArchiveOpenError.corruptedArchive
        }
    }

    private mutating func matchDistance(_ range: inout LZMARangeDecoder, length: Int) throws -> UInt64 {
        let slot = try range.tree(&slots, base: min(length - 2, 3) * 64, bits: 6)
        guard slot >= 4 else { return UInt64(slot) }
        let bits = (slot >> 1) - 1
        let base = UInt64(2 | (slot & 1)) << bits
        if slot < 14 {
            let extra = try range.tree(&distanceBits, base: Int(base) - slot - 1, bits: bits, reverse: true)
            return base + UInt64(extra)
        }
        let high = try range.direct(bits - 4)
        let low = try range.tree(&alignment, base: 0, bits: 4, reverse: true)
        return base + (UInt64(high) << 4) + UInt64(low)
    }
}

private struct LZMAModel {
    struct Probability {
        var value: UInt16 = 1024
        var generation = 0
    }
    var probabilities: [Probability]

    init(_ count: Int) { probabilities = Array(repeating: Probability(), count: count) }
}

private struct LZMARangeDecoder {
    // Two choice bits, two 3-bit trees per position state and one 8-bit tree.
    static let lengthModelSize = 2 + 2 * 16 * 8 + 256
    private var input: ArraySlice<UInt8>
    private var range = UInt32.max
    private var code: UInt32 = 0
    private let generation: Int

    init(_ bytes: ArraySlice<UInt8>, generation: Int) throws {
        guard bytes.count >= 5, bytes.first == 0 else { throw ArchiveOpenError.corruptedArchive }
        self.generation = generation
        input = bytes.dropFirst(5)
        for byte in bytes.dropFirst().prefix(4) { code = (code << 8) | UInt32(byte) }
    }

    private mutating func normalize() throws {
        if range < 1 << 24 {
            guard let byte = input.popFirst() else { throw ArchiveOpenError.corruptedArchive }
            range <<= 8
            code = (code << 8) | UInt32(byte)
        }
    }

    mutating func bit(_ model: inout LZMAModel, _ index: Int) throws -> Int {
        try normalize()
        // Reset on first use so many tiny LZMA2 chunks cannot repeatedly clear every literal model.
        let stored = model.probabilities[index]
        let probability: UInt32 = stored.generation == generation ? UInt32(stored.value) : 1024
        let bound = (range >> 11) * probability
        let next: UInt32
        let bit: Int
        if code < bound {
            range = bound
            next = probability + ((2048 - probability) >> 5)
            bit = 0
        } else {
            range -= bound
            code -= bound
            next = probability - (probability >> 5)
            bit = 1
        }
        model.probabilities[index] = .init(value: UInt16(next), generation: generation)
        return bit
    }

    mutating func tree(_ model: inout LZMAModel, base: Int, bits: Int, reverse: Bool = false) throws -> Int {
        var node = 1
        var reversed = 0
        for shift in 0..<bits {
            let value = try bit(&model, base + node)
            node = 2 * node + value
            if reverse { reversed |= value << shift }
        }
        return reverse ? reversed : node - (1 << bits)
    }

    mutating func length(_ model: inout LZMAModel, _ posState: Int) throws -> Int {
        if try bit(&model, 0) == 0 { return try 2 + tree(&model, base: 2 + posState * 8, bits: 3) }
        if try bit(&model, 1) == 0 { return try 10 + tree(&model, base: 2 + (16 + posState) * 8, bits: 3) }
        return try 18 + tree(&model, base: 2 + 32 * 8, bits: 8)
    }

    mutating func direct(_ bits: Int) throws -> Int {
        var value = 0
        for _ in 0..<bits {
            try normalize()
            range >>= 1
            value <<= 1
            if code >= range {
                code -= range
                value += 1
            }
        }
        return value
    }

    mutating func atEnd() throws -> Bool {
        try normalize()
        return code == 0 && input.isEmpty
    }
}
