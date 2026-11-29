import CZlib
import Foundation

/// Indexes a single-disk ZIP without loading entry payloads at open time.
/// Reads share an immutable index and use positional I/O on the original source.
public final class ZipArchiveReader: ArchiveReading, Sendable {
    private let input: ZipInput
    private let directoryStart: UInt64
    private let entries: [ArchiveEntry]
    private let records: [ArchiveEntry.ID: ZipRecord]
    private let limits: ArchiveOpenLimits
    private let maxCompressedInputBytes: UInt64?

    public convenience init(fileURL: URL, limits: ArchiveOpenLimits) throws {
        try self.init(fileURL: fileURL, limits: limits, maxCompressedInputBytes: nil)
    }

    public convenience init(source: any RandomAccessByteSource, limits: ArchiveOpenLimits) throws {
        try self.init(source: source, limits: limits, maxCompressedInputBytes: nil)
    }

    /// The default caps only empty DEFLATE members at 64 KiB. An explicit cap
    /// applies to each member's declared compressed size. Use `.max` for no cap.
    public convenience init(
        fileURL: URL, limits: ArchiveOpenLimits, maxCompressedInputBytes: UInt64? = nil
    ) throws {
        try self.init(makeSource: { try ZipFile(url: fileURL) }, limits: limits,
                      maxCompressedInputBytes: maxCompressedInputBytes)
    }

    /// The default caps only empty DEFLATE members at 64 KiB. An explicit cap
    /// applies to each member's declared compressed size. Use `.max` for no cap.
    public convenience init(
        source: any RandomAccessByteSource, limits: ArchiveOpenLimits, maxCompressedInputBytes: UInt64? = nil
    ) throws {
        try self.init(makeSource: { source }, limits: limits, maxCompressedInputBytes: maxCompressedInputBytes)
    }

    private init(
        makeSource: () throws -> any RandomAccessByteSource, limits: ArchiveOpenLimits, maxCompressedInputBytes: UInt64?
    ) throws {
        try Task.checkCancellation()
        do {
            let input = ZipInput(try makeSource())
            let directory = try ZipDirectory(input: input, limits: limits)
            self.input = input
            directoryStart = directory.start
            entries = directory.entries
            records = directory.records
            self.limits = limits
            self.maxCompressedInputBytes = maxCompressedInputBytes
        } catch ZipFileError.unreadable {
            throw ArchiveOpenError.unreadableFile
        } catch ZipFileError.shortRead {
            throw ArchiveOpenError.corruptedArchive
        } catch ZipFileError.unsupportedExtraField(let tag) {
            throw ArchiveOpenError.unsupportedEntryExtraField(tag)
        }
    }

    public func listEntries() throws -> [ArchiveEntry] {
        entries
    }

    public func declaredSize(id: ArchiveEntry.ID) -> UInt64? {
        records[id].flatMap { $0.entry.kind == .file ? $0.uncompressed : nil }
    }

    func isStoredEntry(id: ArchiveEntry.ID) -> Bool {
        records[id]?.method == 0
    }

    public func readEntry(id: ArchiveEntry.ID, maxOutputBytes: UInt64) throws -> Data {
        try Task.checkCancellation()
        guard let record = records[id] else { throw ArchiveReadError.entryNotFound(id) }
        guard record.entry.kind == .file else { throw ArchiveReadError.entryIsNotFile(id) }
        guard record.method == 0 || record.method == 8 else {
            throw ArchiveReadError.unsupportedCompressionMethod(record.method)
        }
        do {
            let start = try payloadStart(for: record)
            guard record.method != 0 || record.compressed == record.uncompressed else {
                throw ArchiveReadError.corruptedEntry
            }
            // No successful read can fit the caller's cap if the validated size already exceeds it.
            guard record.uncompressed <= maxOutputBytes else {
                throw ArchiveReadError.outputLimitExceeded(limit: maxOutputBytes)
            }
            try checkCompressedInput(for: record)
            var output = ZipOutput(record: record, limits: limits, callerLimit: maxOutputBytes)
            if record.method == 0 {
                let end = start + record.compressed
                var remaining = record.compressed
                var offset = start
                while remaining > 0 {
                    try Task.checkCancellation()
                    let chunk = try input.read(at: offset, count: Self.chunkLength(remaining), before: end)
                    try chunk.withUnsafeBytes { try output.append($0.bindMemory(to: UInt8.self)) }
                    offset += UInt64(chunk.count)
                    remaining -= UInt64(chunk.count)
                }
            } else {
                try inflateEntry(at: start, compressed: record.compressed, into: &output)
            }
            try Task.checkCancellation()
            return try output.finish()
        } catch ZipFileError.unreadable {
            throw ArchiveReadError.unreadableFile
        } catch ZipFileError.shortRead {
            throw ArchiveReadError.corruptedEntry
        } catch ZipFileError.unsupportedExtraField(let tag) {
            throw ArchiveReadError.unsupportedEntryExtraField(tag)
        }
    }

    /// OCF requires an uncompressed mimetype member. Limit both input and
    /// output to the exact marker length rather than inflating unknown data.
    func matchesStoredEntry(id: ArchiveEntry.ID, bytes: Data) throws -> Bool {
        guard let record = records[id], record.method == 0, record.uncompressed == UInt64(bytes.count),
              record.compressed == record.uncompressed else { return false }
        return try readEntry(id: id, maxOutputBytes: UInt64(bytes.count)) == bytes
    }

    /// Validate the same local header/descriptor, output size and CRC even when
    /// another codec must decode the payload. Never fall back on a validation failure.
    func readWithExternalCodec(
        id: ArchiveEntry.ID, maxOutputBytes: UInt64, decode: (ArchiveEntry, UInt64) throws -> Data
    ) throws -> Data {
        guard let record = records[id], record.entry.kind == .file else {
            throw ArchiveReadError.corruptedEntry
        }
        do {
            _ = try payloadStart(for: record)
        } catch ZipFileError.unreadable {
            throw ArchiveReadError.unreadableFile
        } catch ZipFileError.shortRead {
            throw ArchiveReadError.corruptedEntry
        } catch ZipFileError.unsupportedExtraField(let tag) {
            throw ArchiveReadError.unsupportedEntryExtraField(tag)
        }
        try ArchiveEntrySecurity.checkOutputSize(
            record.uncompressed, declared: record.uncompressed, callerLimit: maxOutputBytes, limits: limits
        )
        try checkCompressedInput(for: record)
        let bytes = try decode(record.entry, record.uncompressed)
        guard UInt64(bytes.count) == record.uncompressed else { throw ArchiveReadError.corruptedEntry }
        let crc = try bytes.withUnsafeBytes { raw in
            let buffer = raw.bindMemory(to: UInt8.self)
            var crc: uLong = 0
            for start in stride(from: 0, to: buffer.count, by: Self.chunkSize) {
                try Task.checkCancellation()
                crc = zipCRC32(crc, UnsafeBufferPointer(rebasing: buffer[start..<min(start + Self.chunkSize, buffer.count)]))
            }
            return crc
        }
        guard crc == record.crc else { throw ArchiveReadError.checksumMismatch }
        return bytes
    }

    private func payloadStart(for record: ZipRecord) throws -> UInt64 {
        guard !record.overlapsEarlierMember else { throw ArchiveReadError.corruptedEntry }
        let end = min(directoryStart, record.nextLocalOffset ?? directoryStart)
        let header = try input.read(at: record.localOffset, count: ZipRecord.localHeaderLength, before: end)
        guard header.zipUInt32(at: 0) == 0x04034b50,
              header.zipUInt16(at: 6) == record.flags, header.zipUInt16(at: 8) == record.method,
              Int(header.zipUInt16(at: 26)) == record.name.count else {
            throw ArchiveReadError.corruptedEntry
        }
        let extraCount = Int(header.zipUInt16(at: 28))
        let headerEnd = record.localOffset + UInt64(ZipRecord.localHeaderLength)
        let variable = try input.readBytes(at: headerEnd, count: record.name.count + extraCount, before: end)
        let name = variable.prefix(record.name.count)
        guard name.elementsEqual(record.name) else {
            throw ArchiveReadError.corruptedEntry
        }
        let extra = try ZipExtraFields(variable.dropFirst(record.name.count))
        try checkLocalUnicodePath(for: record, name: name, field: extra.unicodePath)
        let localCRC = header.zipUInt32(at: 14)
        let localUncompressed32 = header.zipUInt32(at: 22)
        let localCompressed32 = header.zipUInt32(at: 18)
        let localSizes = try Zip64Values.localSizes(
            uncompressed: localUncompressed32, compressed: localCompressed32, extra: extra.zip64
        )
        let descriptor = record.flags & 0x0008 != 0
        guard localCRC == record.crc || (descriptor && localCRC == 0),
              localSizes.uncompressed == record.uncompressed || (descriptor && localSizes.uncompressed == 0),
              localSizes.compressed == record.compressed || (descriptor && localSizes.compressed == 0) else {
            throw ArchiveReadError.corruptedEntry
        }
        let start = headerEnd + UInt64(variable.count)
        guard record.compressed <= end - start else { throw ArchiveReadError.corruptedEntry }
        if descriptor {
            let wide = record.usesZip64Sizes || localCompressed32 == .max || localUncompressed32 == .max
            try checkDescriptor(for: record, at: start + record.compressed, before: end,
                                wide: wide, hasZip64Extra: record.hasZip64Extra || extra.zip64 != nil)
        }
        return start
    }

    private func checkLocalUnicodePath(
        for record: ZipRecord, name: ArraySlice<UInt8>, field: ArraySlice<UInt8>?
    ) throws {
        guard let candidate = ZipEntryPath.unicodeOverride(for: name, flags: record.flags, field: field),
              let path = ZipEntryPath.decodeUTF8(candidate) else { return }
        do {
            try ArchiveEntrySecurity.checkPathByteLimit(UInt64(candidate.count), limit: limits.maxPathBytes)
            try ArchiveEntrySecurity.checkComponentLimit(candidate, limit: limits.maxPathComponents)
            _ = try ArchiveEntrySecurity.components(of: path)
            guard !record.usesUnicodeOverride || path == record.entry.path else {
                throw ArchiveReadError.corruptedEntry
            }
        } catch is ArchiveOpenError {
            throw ArchiveReadError.corruptedEntry
        }
    }

    private func checkDescriptor(
        for record: ZipRecord, at offset: UInt64, before end: UInt64, wide: Bool, hasZip64Extra: Bool
    ) throws {
        func matches(wide: Bool) throws -> Bool {
            let minimum = wide ? 20 : 12
            let length = Int(min(UInt64(minimum + 4), end - offset))
            guard length >= minimum else { return false }
            let bytes = try input.read(at: offset, count: length, before: end)
            func matchesFields(at index: Int) -> Bool {
                let compressed = wide ? bytes.zipUInt64(at: index + 4) : UInt64(bytes.zipUInt32(at: index + 4))
                let uncompressed = wide ? bytes.zipUInt64(at: index + 12) : UInt64(bytes.zipUInt32(at: index + 8))
                return bytes.zipUInt32(at: index) == record.crc &&
                    compressed == record.compressed && uncompressed == record.uncompressed
            }
            // A signature is optional and is also a possible unsigned descriptor CRC.
            return matchesFields(at: 0) ||
                (length == minimum + 4 && bytes.zipUInt32(at: 0) == 0x08074b50 && matchesFields(at: 4))
        }
        if try matches(wide: wide) { return }
        if !wide, hasZip64Extra, try matches(wide: true) { return }
        throw ArchiveReadError.corruptedEntry
    }

    private func checkCompressedInput(for record: ZipRecord) throws {
        let limit = maxCompressedInputBytes ?? (record.method == 8 && record.uncompressed == 0 ? 64 * 1_024 : .max)
        guard record.compressed <= limit else { throw ArchiveReadError.entryTooLarge(limit: limit) }
    }

    private static let chunkSize = 64 * 1_024

    private static func chunkLength(_ remaining: UInt64) -> Int {
        Int(min(remaining, UInt64(chunkSize)))
    }

    private func inflateEntry(at start: UInt64, compressed: UInt64, into output: inout ZipOutput) throws {
        var stream = z_stream()
        guard archivekit_inflate_init(&stream, -15) == Z_OK else { throw ArchiveReadError.corruptedEntry }
        defer { inflateEnd(&stream) }

        var buffer = [UInt8](repeating: 0, count: Self.chunkSize)
        let end = start + compressed
        var remaining = compressed
        var offset = start
        while true {
            try Task.checkCancellation()
            let chunk = try input.read(at: offset, count: Self.chunkLength(remaining), before: end)
            remaining -= UInt64(chunk.count)
            offset += UInt64(chunk.count)
            let finished = try chunk.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                let source = bytes.bindMemory(to: UInt8.self)
                stream.next_in = UnsafeMutablePointer(mutating: source.baseAddress)
                stream.avail_in = uInt(source.count)
                defer { stream.next_in = nil }
                repeat {
                    try Task.checkCancellation()
                    let available = stream.avail_in
                    let status = try buffer.withUnsafeMutableBufferPointer { destination in
                        stream.next_out = destination.baseAddress
                        stream.avail_out = uInt(destination.count)
                        let status = inflate(&stream, Z_NO_FLUSH)
                        stream.next_out = nil
                        guard status == Z_OK || status == Z_STREAM_END else {
                            throw ArchiveReadError.corruptedEntry
                        }
                        let produced = destination.count - Int(stream.avail_out)
                        try output.append(UnsafeBufferPointer(start: destination.baseAddress, count: produced))
                        return status
                    }
                    if status == Z_STREAM_END {
                        guard stream.avail_in == 0, remaining == 0 else { throw ArchiveReadError.corruptedEntry }
                        return true
                    }
                    guard available != stream.avail_in || stream.avail_out != uInt(Self.chunkSize) else {
                        throw ArchiveReadError.corruptedEntry
                    }
                } while stream.avail_in > 0
                return false
            }
            if finished { return }
            // With no input left, the next call drains any pending output or reports truncation.
        }
    }
}

private struct ZipOutput {
    let record: ZipRecord
    let limits: ArchiveOpenLimits
    let callerLimit: UInt64
    private var bytes = Data()
    private var crc: uLong = 0

    init(record: ZipRecord, limits: ArchiveOpenLimits, callerLimit: UInt64) {
        self.record = record
        self.limits = limits
        self.callerLimit = callerLimit
        let limit = min(callerLimit, limits.maxEntryBytes)
        if record.uncompressed <= limit, record.uncompressed <= 16 * 1_024 * 1_024,
           !ArchiveEntrySecurity.ratioExceeded(record.uncompressed, record.compressed, limits: limits) {
            bytes.reserveCapacity(Int(record.uncompressed))
        }
    }

    mutating func append(_ chunk: UnsafeBufferPointer<UInt8>) throws {
        guard !chunk.isEmpty else { return }
        let count = UInt64(bytes.count) + UInt64(chunk.count)
        // Other entries' declared sizes were budgeted at open. No successful read can exceed its own slot.
        // The full compressed span is the denominator; a successful decoder must consume it exactly.
        try ArchiveEntrySecurity.checkOutputSize(
            count, declared: record.uncompressed, callerLimit: callerLimit, limits: limits,
            compressedBytes: record.compressed
        )
        crc = zipCRC32(crc, chunk)
        bytes.append(chunk.baseAddress!, count: chunk.count)
    }

    func finish() throws -> Data {
        guard UInt64(bytes.count) == record.uncompressed else { throw ArchiveReadError.corruptedEntry }
        guard crc == record.crc else { throw ArchiveReadError.checksumMismatch }
        return bytes
    }
}
