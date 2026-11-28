import CZlib
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Builds a single-disk ZIP at a private temporary path next to the destination.
/// Enqueue additions in the desired archive order by awaiting each call.
/// File payloads are streamed; only the central-directory metadata stays in memory.
/// A failure, cancellation, or dropping the writer discards the unfinished archive.
public actor ZipArchiveWriter {
    public enum Compression: UInt16, Sendable {
        case stored = 0
        case deflate = 8
    }

    public enum WriteError: Error, Sendable, Equatable {
        case closed
        case invalidDestination
        case unreadableSource
        case pathTooLong(String)
        case archiveTooLarge
        case compressionFailed(Int32)
    }

    public nonisolated let destinationURL: URL
    private let temporaryURL: URL
    private let forceZip64: Bool
    private var output: FileHandle?
    private var offset: UInt64 = 0
    private var entries: [Entry] = []
    private var paths: Set<[String]> = []
    private static let chunkSize = 64 * 1_024
    private static let utf8Flag: UInt16 = 0x0800
    private static let dosDate: UInt32 = 0x00210000 // 1980-01-01 00:00, no source timestamp
    private static let sizeLimit = UInt64(UInt32.max) // Reserved as the Zip64 sentinel.

    /// The destination's parent must already exist. With `forceZip64`, both
    /// entry headers and the end records use Zip64 even for a small archive.
    public init(destinationURL: URL, forceZip64: Bool = false) throws {
        try Task.checkCancellation()
        guard destinationURL.isFileURL, !destinationURL.lastPathComponent.isEmpty else {
            throw WriteError.invalidDestination
        }
        let temporaryURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".archivekit-\(UUID().uuidString).tmp")
        let descriptor = temporaryURL.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600) } ?? -1
        }
        guard descriptor >= 0 else { throw Self.posixError() }
        self.destinationURL = destinationURL
        self.temporaryURL = temporaryURL
        self.forceZip64 = forceZip64
        output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    deinit {
        if let output { Self.discard(output, at: temporaryURL) }
    }

    /// Adds a regular file at a safe, relative ZIP path, reading at most 64 KiB
    /// at a time. The source file should not be modified while it is being added.
    public func addFile(at sourceURL: URL, path: String, compression: Compression = .deflate) throws {
        try perform {
            let source: ZipFile
            do { source = try ZipFile(url: sourceURL) }
            catch { throw WriteError.unreadableSource }
            try add(path: path, size: source.byteCount, compression: compression) { offset, count in
                do { return try source.read(at: offset, count: count) }
                catch { throw WriteError.unreadableSource }
            }
        }
    }

    /// Adds bytes as a regular file at a safe, relative ZIP path.
    public func addData(_ data: Data, path: String, compression: Compression = .deflate) throws {
        try perform {
            try add(path: path, size: UInt64(data.count), compression: compression) { offset, count in
                let start = data.startIndex + Int(offset)
                return data[start..<(start + count)]
            }
        }
    }

    /// Closes the archive and atomically publishes it, replacing any existing
    /// file at the destination. Until publication the destination is untouched.
    /// An empty ZIP is valid. No more additions are allowed after finalizing.
    public func finalize() throws {
        try perform {
            try validateFilePrefixes()
            let directoryOffset = offset
            var zip64 = forceZip64
            for entry in entries {
                try Task.checkCancellation()
                zip64 = zip64 || entry.wideSizes || entry.wideOffset
                try emit(entry.centralHeader())
            }
            let directorySize = offset - directoryOffset
            let count = UInt64(entries.count)
            if zip64 || directorySize >= Self.sizeLimit || directoryOffset >= Self.sizeLimit || count >= UInt16.max {
                try writeZip64End(count: count, size: directorySize, start: directoryOffset)
            }
            var end = Data()
            end.zipAppend(UInt32(0x06054b50))
            end.zipAppend(UInt32(0)) // This disk and directory start disk
            end.zipAppend(UInt16(clamping: count))
            end.zipAppend(UInt16(clamping: count))
            end.zipAppend(UInt32(clamping: directorySize))
            end.zipAppend(UInt32(clamping: directoryOffset))
            end.zipAppend(UInt16(0)) // Comment length
            try emit(end)

            let handle = try requireOutput()
            try handle.synchronize()
            try handle.close()
            try Task.checkCancellation()
            let status = temporaryURL.withUnsafeFileSystemRepresentation { from in
                destinationURL.withUnsafeFileSystemRepresentation { to in
                    guard let from, let to else { return Int32(-1) }
                    return rename(from, to)
                }
            }
            guard status == 0 else { throw Self.posixError() }
            output = nil
            releaseIndex()
        }
    }

    /// Discards an unfinished archive. Safe to call after close. To interrupt
    /// an in-flight addition or finalize, cancel the task awaiting that call.
    public func cancel() {
        guard let output else { return }
        Self.discard(output, at: temporaryURL)
        self.output = nil
        releaseIndex()
    }

    private func perform(_ operation: () throws -> Void) throws {
        _ = try requireOutput()
        do {
            try Task.checkCancellation()
            try operation()
        } catch {
            cancel()
            throw error
        }
    }

    private func add(
        path: String, size: UInt64, compression: Compression, read: (UInt64, Int) throws -> Data
    ) throws {
        let name = path.utf8
        guard name.count <= UInt16.max else { throw WriteError.pathTooLong(path) }
        guard name.last != 0x2f else { throw ArchiveOpenError.unsafePath(path) }
        let key = try ArchiveEntrySecurity.components(of: path).map(archiveCaseKey)
        guard paths.insert(key).inserted else { throw ArchiveOpenError.duplicatePath(path) }

        var stream = z_stream()
        if compression == .deflate {
            let status = archivekit_deflate_init(&stream, -15) // ZIP requires raw DEFLATE.
            guard status == Z_OK else { throw WriteError.compressionFailed(status) }
        }
        defer { if compression == .deflate { _ = deflateEnd(&stream) } }
        // The local header must leave enough room for both sizes. Ask the
        // compressor for a bound before writing any of the entry.
        let wideSizes = forceZip64 || size >= Self.sizeLimit ||
            (compression == .deflate && deflateBound(&stream, uLong(size)) >= Self.sizeLimit)
        let mutatingOffset = offset
        var entry = Entry(
            name: Data(name), compression: compression, size: size, offset: mutatingOffset,
            wideSizes: wideSizes, wideOffset: forceZip64 || mutatingOffset >= Self.sizeLimit
        )
        try emit(entry.localHeader())
        let payloadStart = offset
        var crc: uLong = 0
        var consumed: UInt64 = 0
        var buffer = [UInt8](repeating: 0, count: compression == .deflate ? Self.chunkSize : 0)
        while consumed < size {
            try Task.checkCancellation()
            let count = Int(min(size - consumed, UInt64(Self.chunkSize)))
            let bytes = try read(consumed, count)
            guard bytes.count == count else { throw WriteError.unreadableSource }
            consumed += UInt64(count)
            try bytes.withUnsafeBytes { raw in
                let input = raw.bindMemory(to: UInt8.self)
                crc = zipCRC32(crc, input)
                if compression == .deflate {
                    try deflate(input, stream: &stream, buffer: &buffer, flush: Z_NO_FLUSH)
                }
            }
            if compression == .stored { try emit(bytes) }
        }
        if compression == .deflate {
            try deflate(UnsafeBufferPointer(start: nil, count: 0), stream: &stream, buffer: &buffer, flush: Z_FINISH)
        }
        try Task.checkCancellation()
        entry.crc = UInt32(crc)
        entry.compressed = offset - payloadStart
        guard wideSizes || entry.compressed < Self.sizeLimit else { throw WriteError.archiveTooLarge }

        // Patch CRC and sizes in place after streaming; no data descriptor is needed.
        let handle = try requireOutput()
        try handle.seek(toOffset: entry.offset)
        try handle.write(contentsOf: entry.localHeader())
        try handle.seek(toOffset: offset)
        entries.append(entry)
    }

    private func deflate(
        _ input: UnsafeBufferPointer<UInt8>, stream: inout z_stream, buffer: inout [UInt8], flush: Int32
    ) throws {
        stream.next_in = UnsafeMutablePointer(mutating: input.baseAddress)
        stream.avail_in = uInt(input.count)
        defer { stream.next_in = nil }
        repeat {
            try Task.checkCancellation()
            let status = try buffer.withUnsafeMutableBufferPointer { destination in
                stream.next_out = destination.baseAddress
                stream.avail_out = uInt(destination.count)
                let status = CZlib.deflate(&stream, flush)
                stream.next_out = nil
                guard status == Z_OK || (flush == Z_FINISH && status == Z_STREAM_END) else {
                    throw WriteError.compressionFailed(status)
                }
                let produced = destination.count - Int(stream.avail_out)
                if produced != 0 {
                    try emit(Data(bytes: destination.baseAddress!, count: produced))
                }
                return status
            }
            if status == Z_STREAM_END { return }
        } while stream.avail_in > 0 || flush == Z_FINISH
    }

    private func validateFilePrefixes() throws {
        let ordered = try paths.sorted {
            try Task.checkCancellation()
            return $0.lexicographicallyPrecedes($1)
        }
        for (path, next) in zip(ordered, ordered.dropFirst()) {
            try Task.checkCancellation()
            if next.starts(with: path) { throw ArchiveOpenError.duplicatePath(path.joined(separator: "/")) }
        }
    }

    private func writeZip64End(count: UInt64, size: UInt64, start: UInt64) throws {
        let wideEndOffset = offset
        var end = Data()
        end.zipAppend(UInt32(0x06064b50))
        end.zipAppend(UInt64(44)) // Remaining Zip64 EOCD length
        end.zipAppend(UInt16(45))
        end.zipAppend(UInt16(45))
        end.zipAppend(UInt64(0)) // Single disk
        end.zipAppend(count)
        end.zipAppend(count)
        end.zipAppend(size)
        end.zipAppend(start)
        end.zipAppend(UInt32(0x07064b50))
        end.zipAppend(UInt32(0))
        end.zipAppend(wideEndOffset)
        end.zipAppend(UInt32(1))
        try emit(end)
    }

    private func emit(_ data: Data) throws {
        guard UInt64(data.count) <= UInt64(Int64.max) - offset else { throw WriteError.archiveTooLarge }
        try requireOutput().write(contentsOf: data)
        offset += UInt64(data.count)
    }

    private func requireOutput() throws -> FileHandle {
        guard let output else { throw WriteError.closed }
        return output
    }

    private func releaseIndex() {
        entries = []
        paths = []
    }

    private static func discard(_ output: FileHandle, at url: URL) {
        try? output.close()
        try? FileManager.default.removeItem(at: url)
    }

    private static func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private struct Entry {
        let name: Data
        let compression: Compression
        let size: UInt64
        let offset: UInt64
        let wideSizes: Bool
        let wideOffset: Bool
        var crc: UInt32 = 0
        var compressed: UInt64 = 0

        private var version: UInt16 { wideSizes || wideOffset ? 45 : 20 }

        private func extra(includeOffset: Bool) -> Data {
            var extra = Data()
            let length = (wideSizes ? 16 : 0) + (includeOffset ? 8 : 0)
            guard length != 0 else { return extra }
            extra.zipAppend(UInt16(0x0001))
            extra.zipAppend(UInt16(length))
            if wideSizes {
                extra.zipAppend(size)
                extra.zipAppend(compressed)
            }
            if includeOffset { extra.zipAppend(offset) }
            return extra
        }

        private func appendCommonFields(to header: inout Data) {
            header.zipAppend(version)
            header.zipAppend(utf8Flag)
            header.zipAppend(compression.rawValue)
            header.zipAppend(dosDate)
            header.zipAppend(crc)
            header.zipAppend(wideSizes ? UInt32.max : UInt32(compressed))
            header.zipAppend(wideSizes ? UInt32.max : UInt32(size))
        }

        func localHeader() -> Data {
            let extra = extra(includeOffset: false)
            var header = Data()
            header.zipAppend(UInt32(0x04034b50))
            appendCommonFields(to: &header)
            header.zipAppend(UInt16(name.count))
            header.zipAppend(UInt16(extra.count))
            header.append(name)
            header.append(extra)
            return header
        }

        func centralHeader() -> Data {
            let extra = extra(includeOffset: wideOffset)
            var header = Data()
            header.zipAppend(UInt32(0x02014b50))
            header.zipAppend(UInt16(3 << 8) | version) // Unix creator
            appendCommonFields(to: &header)
            header.zipAppend(UInt16(name.count))
            header.zipAppend(UInt16(extra.count))
            header.zipAppend(UInt16(0)) // Comment length
            header.zipAppend(UInt16(0)) // Disk start
            header.zipAppend(UInt16(0)) // Internal attributes
            header.zipAppend(UInt32(0o100644) << 16) // Regular file
            header.zipAppend(wideOffset ? UInt32.max : UInt32(offset))
            header.append(name)
            header.append(extra)
            return header
        }
    }
}

private extension Data {
    mutating func zipAppend<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
