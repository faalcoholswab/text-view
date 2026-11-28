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

    public convenience init(fileURL: URL, limits: ArchiveOpenLimits) throws {
        try self.init(makeSource: { try ZipFile(url: fileURL) }, limits: limits)
    }

    public convenience init(source: any RandomAccessByteSource, limits: ArchiveOpenLimits) throws {
        try self.init(makeSource: { source }, limits: limits)
    }

    private init(makeSource: () throws -> any RandomAccessByteSource, limits: ArchiveOpenLimits) throws {
        try Task.checkCancellation()
        do {
            let input = ZipInput(try makeSource())
            let directory = try ZipDirectory(input: input, limits: limits)
            self.input = input
            directoryStart = directory.start
            entries = directory.entries
            records = directory.records
            self.limits = limits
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
            var output = ZipOutput(record: record, limits: limits, callerLimit: maxOutputBytes)
            if record.method == 0 {
                var remaining = record.compressed
                var offset = start
                while remaining > 0 {
                    try Task.checkCancellation()
                    let chunk = try input.read(at: offset, count: Self.chunkLength(remaining), before: directoryStart)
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
        let header = try input.read(at: record.localOffset, count: 30, before: directoryStart)
        guard header.zipUInt32(at: 0) == 0x04034b50,
              header.zipUInt16(at: 6) == record.flags, header.zipUInt16(at: 8) == record.method,
              Int(header.zipUInt16(at: 26)) == record.name.count else {
            throw ArchiveReadError.corruptedEntry
        }
        let extraCount = Int(header.zipUInt16(at: 28))
        let variable = try input.readBytes(at: record.localOffset + 30, count: record.name.count + extraCount,
                                           before: directoryStart)
        guard variable.prefix(record.name.count).elementsEqual(record.name) else {
            throw ArchiveReadError.corruptedEntry
        }
        let extra = try ZipExtraFields(variable.dropFirst(record.name.count))
        var zip64 = Zip64Values(extra.zip64)
        let localCRC = header.zipUInt32(at: 14)
        let localUncompressed32 = header.zipUInt32(at: 22)
        let localCompressed32 = header.zipUInt32(at: 18)
        let localUncompressed = try zip64.sizeOrOffset(localUncompressed32)
        let localCompressed = try zip64.sizeOrOffset(localCompressed32)
        let descriptor = record.flags & 0x0008 != 0
        guard localCRC == record.crc || (descriptor && localCRC == 0),
              localUncompressed == record.uncompressed || (descriptor && localUncompressed == 0),
              localCompressed == record.compressed || (descriptor && localCompressed == 0) else {
            throw ArchiveReadError.corruptedEntry
        }
        let start = record.localOffset + 30 + UInt64(variable.count)
        guard record.compressed <= directoryStart - start else { throw ArchiveReadError.corruptedEntry }
        if descriptor {
            let wide = record.usesZip64Sizes || localCompressed32 == .max || localUncompressed32 == .max
            try checkDescriptor(for: record, at: start + record.compressed, wide: wide)
        }
        return start
    }

    private func checkDescriptor(for record: ZipRecord, at offset: UInt64, wide: Bool) throws {
        let fieldBytes = wide ? 8 : 4
        let minimum = 4 + 2 * fieldBytes
        let length = Int(min(UInt64(minimum + 4), directoryStart - offset))
        guard length >= minimum else { throw ArchiveReadError.corruptedEntry }
        let bytes = try input.read(at: offset, count: length, before: directoryStart)
        func matches(at index: Int) -> Bool {
            let compressed = wide ? bytes.zipUInt64(at: index + 4) : UInt64(bytes.zipUInt32(at: index + 4))
            let uncompressed = wide ? bytes.zipUInt64(at: index + 12) : UInt64(bytes.zipUInt32(at: index + 8))
            return bytes.zipUInt32(at: index) == record.crc &&
                compressed == record.compressed && uncompressed == record.uncompressed
        }
        // A signature is optional and is also a possible unsigned descriptor CRC.
        guard matches(at: 0) ||
                (length == minimum + 4 && bytes.zipUInt32(at: 0) == 0x08074b50 && matches(at: 4)) else {
            throw ArchiveReadError.corruptedEntry
        }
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
        var remaining = compressed
        var offset = start
        while true {
            try Task.checkCancellation()
            let chunk = try input.read(at: offset, count: Self.chunkLength(remaining), before: directoryStart)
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
