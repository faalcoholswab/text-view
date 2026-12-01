#if canImport(libarchive)
import ArchiveKit
import Darwin
import Foundation
import libarchive

struct LibArchiveCodecProvider: SevenZipFileSourceProvider {
    let formats: Set<ArchiveFormat> = [.rar4, .rar5, .sevenZip, .zip]

    func open(fileURL: URL, format: ArchiveFormat, limits: ArchiveOpenLimits) throws -> any ArchiveReading {
        try open(fileURL: fileURL, format: format, limits: limits, allowsDiskCache: true)
    }

    func open(
        fileURL: URL, format: ArchiveFormat, limits: ArchiveOpenLimits, allowsDiskCache: Bool
    ) throws -> any ArchiveReading {
        try LibArchiveReader(fileURL: fileURL, format: format, limits: limits, allowsDiskCache: allowsDiskCache)
    }

    func prepareSevenZipFile(fileURL: URL, allowsDiskCache: Bool) throws -> any SevenZipFileOpening {
        try LibArchiveReader.FileSource(fileURL: fileURL, allowsDiskCache: allowsDiskCache)
    }
}

final class LibArchiveReader: ArchiveReading, @unchecked Sendable {
    private struct Metadata: Equatable {
        let path: String
        let kind: ArchiveEntry.Kind
        let size: UInt64
    }

    private struct Record {
        let entry: ArchiveEntry
        let metadata: Metadata
    }

    private let source: FileSource
    private let format: ArchiveFormat
    private let limits: ArchiveOpenLimits
    private let validatedHeader: SevenZipHeaderPreflight.Capture?
    private let records: [Record]
    private let ordinals: [ArchiveEntry.ID: Int]
    private let cacheLease: ArchiveEntryDiskCache.Lease?
    private let lock = NSLock()
    // The native decoder and entry ordinal advance together under the lock.
    private var cursor: NativeReader?
    private var nextOrdinal = 0

    convenience init(fileURL: URL, format: ArchiveFormat, limits: ArchiveOpenLimits, allowsDiskCache: Bool = true) throws {
        let source = try FileSource(fileURL: fileURL, allowsDiskCache: allowsDiskCache)
        let header = format == .sevenZip ? try SevenZipHeaderPreflight.capture(source: source, limits: limits) : nil
        try self.init(source: source, format: format, limits: limits, validatedHeader: header)
    }

    private init(
        source: FileSource, format: ArchiveFormat, limits: ArchiveOpenLimits,
        validatedHeader: SevenZipHeaderPreflight.Capture?
    ) throws {
        let records = try Self.index(source: source, format: format, limits: limits, validatedHeader: validatedHeader)
        self.source = source
        self.format = format
        self.limits = limits
        self.validatedHeader = validatedHeader
        self.records = records
        ordinals = Dictionary(uniqueKeysWithValues: records.enumerated().map { ($0.element.entry.id, $0.offset) })
        cacheLease = source.cacheLease
    }

    deinit {
        cursor = nil // Free libarchive before FileHandle closes the descriptor.
        if let cacheLease { ArchiveEntryDiskCache.shared.schedulePurge(lease: cacheLease) }
    }

    func listEntries() throws -> [ArchiveEntry] { records.map(\.entry) }

    func declaredSize(id: ArchiveEntry.ID) -> UInt64? {
        guard let index = ordinals[id], records[index].entry.kind == .file else { return nil }
        return records[index].metadata.size
    }

    func readEntry(id: ArchiveEntry.ID, maxOutputBytes: UInt64) throws -> Data {
        try lock.withLock {
            try Task.checkCancellation()
            guard let ordinal = ordinals[id] else { throw ArchiveReadError.entryNotFound(id) }
            let target = records[ordinal].metadata
            guard target.kind == .file else { throw ArchiveReadError.entryIsNotFile(id) }
            try ArchiveEntrySecurity.checkOutputSize(
                target.size, declared: target.size, callerLimit: maxOutputBytes, limits: limits
            )
            if let cacheLease, let cached = ArchiveEntryDiskCache.shared.read(lease: cacheLease, id: id) {
                try Task.checkCancellation()
                return cached
            }
            do {
                let reader = try advance(to: ordinal)
                let data = try reader.read(size: target.size, maxOutputBytes: maxOutputBytes, limits: limits)
                nextOrdinal += 1
                try Task.checkCancellation()
                if let cacheLease { ArchiveEntryDiskCache.shared.store(data, lease: cacheLease, id: id) }
                return data
            } catch {
                // Never reuse a decoder after a partial or cancelled read.
                cursor = nil
                nextOrdinal = 0
                throw error
            }
        }
    }

    private func advance(to ordinal: Int) throws -> NativeReader {
        if ordinal < nextOrdinal { cursor = nil }
        if cursor == nil {
            cursor = try NativeReader(source: source, format: format, validatedHeader: validatedHeader)
            nextOrdinal = 0
        }
        guard let cursor else { throw ArchiveReadError.corruptedEntry }
        while nextOrdinal <= ordinal {
            try Task.checkCancellation()
            guard let header = try cursor.next(), header == records[nextOrdinal].metadata else {
                throw ArchiveReadError.corruptedEntry
            }
            if nextOrdinal == ordinal { return cursor }
            try cursor.advancePast(size: header.size, limits: limits)
            nextOrdinal += 1
        }
        throw ArchiveReadError.corruptedEntry
    }

    private static func index(
        source: FileSource, format: ArchiveFormat, limits: ArchiveOpenLimits,
        validatedHeader: SevenZipHeaderPreflight.Capture?
    ) throws -> [Record] {
        var records: [Record] = []
        try walk(source: source, format: format, limits: limits, validatedHeader: validatedHeader) { reader, header in
            records.append(Record(entry: ArchiveEntry(path: header.path, kind: header.kind), metadata: header))
            try reader.advancePast(size: header.size, limits: limits)
        }
        return records
    }

    static func validateRAR5Comic(
        fileURL: URL, limits: ArchiveOpenLimits, maxPageBytes: UInt64, canDecode: (Data) -> Bool
    ) throws -> StreamingComicValidation? {
        let source = try FileSource(fileURL: fileURL, allowsDiskCache: false)
        guard try ArchiveFormatDetector.detect(source: source) == .rar5 else { return nil }
        var result = StreamingComicValidation.noPages
        try walk(source: source, format: .rar5, limits: limits, validatedHeader: nil) { reader, header in
            try autoreleasepool {
                try result.consume(ArchiveEntry(path: header.path, kind: header.kind), size: header.size, maxPageBytes: maxPageBytes) {
                    let bytes = try reader.read(size: header.size, maxOutputBytes: limits.maxEntryBytes, limits: limits)
                    return canDecode(bytes)
                } drain: {
                    try reader.advancePast(size: header.size, limits: limits)
                }
            }
        }
        return result
    }

    private static func walk(
        source: FileSource, format: ArchiveFormat, limits: ArchiveOpenLimits,
        validatedHeader: SevenZipHeaderPreflight.Capture?, visit: (NativeReader, Metadata) throws -> Void
    ) throws {
        // archive_read_open_fd borrows the FileHandle's descriptor.
        defer { withExtendedLifetime(source.file) {} }
        let reader = try NativeReader(source: source, format: format, validatedHeader: validatedHeader)
        var security = ArchiveEntrySecurity(limits: limits)
        while let header = try reader.next() {
            try security.register(path: header.path, kind: header.kind, uncompressedBytes: header.size)
            // ZIP has stricter per-entry ratio checks in its authoritative Swift index.
            if format != .zip { try security.checkArchiveRatio(compressedBytes: source.byteCount) }
            try visit(reader, header)
        }
        try reader.finish()
    }

    /// Reads the same open inode that the native decoder will use, without moving its cursor.
    fileprivate struct FileSource: SevenZipFileOpening {
        let file: FileHandle
        let byteCount: UInt64
        let cacheLease: ArchiveEntryDiskCache.Lease?

        init(fileURL: URL, allowsDiskCache: Bool) throws {
            try Task.checkCancellation()
            guard fileURL.isFileURL else { throw ArchiveOpenError.unreadableFile }
            // Bind cache eligibility before opening a descriptor that could outlive a vault transition.
            cacheLease = allowsDiskCache ? ArchiveEntryDiskCache.shared.readerLease() : nil
            let fd = fileURL.withUnsafeFileSystemRepresentation { path in
                path.map { Darwin.open($0, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW) } ?? -1
            }
            guard fd >= 0 else { throw ArchiveOpenError.unreadableFile }
            file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0,
                  info.st_mode & mode_t(Darwin.S_IFMT) == mode_t(Darwin.S_IFREG), info.st_size >= 0 else {
                throw ArchiveOpenError.unreadableFile
            }
            byteCount = UInt64(info.st_size)
        }

        func open(validatedHeader: SevenZipHeaderPreflight.Capture) throws -> any ArchiveReading {
            try LibArchiveReader(source: self, format: .sevenZip, limits: validatedHeader.limits, validatedHeader: validatedHeader)
        }

        func read(at offset: UInt64, count: Int) throws -> Data {
            guard count >= 0, offset <= byteCount, UInt64(count) <= byteCount - offset else {
                throw ArchiveOpenError.corruptedArchive
            }
            var data = Data(count: count)
            try data.withUnsafeMutableBytes { buffer in
                guard let base = buffer.baseAddress else { return }
                var total = 0
                while total < count {
                    try Task.checkCancellation()
                    let n = pread(file.fileDescriptor, base.advanced(by: total), count - total, off_t(offset + UInt64(total)))
                    if n == 0 { throw ArchiveOpenError.corruptedArchive }
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw ArchiveOpenError.unreadableFile
                    }
                    total += n
                }
            }
            return data
        }
    }

    private final class NativeReader {
        private let handle: OpaquePointer
        private let format: ArchiveFormat
        private let input: Unmanaged<SevenZipInput>?
        private static let chunkSize = 64 * 1_024
        private var chunk = [UInt8](repeating: 0, count: NativeReader.chunkSize)

        init(source: FileSource, format: ArchiveFormat, validatedHeader: SevenZipHeaderPreflight.Capture?) throws {
            let fd = source.file.fileDescriptor
            guard format == .sevenZip || lseek(fd, 0, SEEK_SET) == 0, let handle = archive_read_new() else {
                throw ArchiveOpenError.unreadableFile
            }
            var input: Unmanaged<SevenZipInput>?
            do {
                try Self.check(archive_read_support_filter_none(handle), handle: handle)
                let status: Int32
                switch format {
                case .rar4: status = archive_read_support_format_rar(handle)
                case .rar5: status = archive_read_support_format_rar5(handle)
                case .sevenZip: status = archive_read_support_format_7zip(handle)
                case .zip: status = archive_read_support_format_zip_seekable(handle)
                }
                try Self.check(status, handle: handle)
                if format == .sevenZip {
                    guard let validatedHeader else { throw ArchiveOpenError.corruptedArchive }
                    let context = Unmanaged.passRetained(try SevenZipInput(header: validatedHeader))
                    input = context
                    try Self.check(SevenZipInput.open(handle, context: context), handle: handle, input: context)
                } else {
                    try Self.check(archive_read_open_fd(handle, fd, Self.chunkSize), handle: handle)
                }
            } catch {
                _ = archive_read_free(handle)
                input?.release()
                throw error
            }
            self.handle = handle
            self.format = format
            self.input = input
        }

        deinit {
            _ = archive_read_free(handle)
            input?.release()
        }

        private final class SevenZipInput {
            private let header: SevenZipHeaderPreflight.Capture
            private let size: Int64
            private var position: Int64 = 0
            private var readError: Error?
            // libarchive borrows NSData.bytes until the next read callback.
            private var buffer = NSData()

            init(header: SevenZipHeaderPreflight.Capture) throws {
                guard let size = Int64(exactly: header.byteCount) else { throw ArchiveOpenError.corruptedArchive }
                self.size = size
                self.header = header
            }

            static func open(_ handle: OpaquePointer, context: Unmanaged<SevenZipInput>) -> Int32 {
                let status = archive_read_set_seek_callback(handle) { _, opaque, offset, whence in
                    guard let opaque else { return Int64(ARCHIVE_FATAL) }
                    return Unmanaged<SevenZipInput>.fromOpaque(opaque).takeUnretainedValue().seek(offset, whence: whence)
                }
                guard status == ARCHIVE_OK else { return status }
                return archive_read_open2(handle, context.toOpaque(), nil, { _, opaque, destination in
                    guard let opaque, let destination else { return numericCast(ARCHIVE_FATAL) }
                    let input = Unmanaged<SevenZipInput>.fromOpaque(opaque).takeUnretainedValue()
                    guard input.readError == nil else { return numericCast(ARCHIVE_FATAL) }
                    do {
                        let block = try input.read()
                        destination.pointee = block.bytes
                        return numericCast(block.length)
                    } catch {
                        input.readError = error
                        return numericCast(ARCHIVE_FATAL)
                    }
                }, { _, opaque, request in
                    guard let opaque else { return Int64(ARCHIVE_FATAL) }
                    let input = Unmanaged<SevenZipInput>.fromOpaque(opaque).takeUnretainedValue()
                    let skipped = min(max(0, request), input.size - input.position)
                    input.position += skipped
                    return skipped
                }, nil)
            }

            func rethrowReadError() throws {
                if let readError { throw readError }
            }

            private func read() throws -> NSData {
                let count = Int(min(Int64(NativeReader.chunkSize), size - position))
                buffer = try header.read(at: UInt64(position), count: count) as NSData
                position += Int64(count)
                return buffer
            }

            private func seek(_ offset: Int64, whence: Int32) -> Int64 {
                let base: Int64
                switch whence {
                case SEEK_SET: base = 0
                case SEEK_CUR: base = position
                case SEEK_END: base = size
                default: return Int64(ARCHIVE_FATAL)
                }
                let (target, overflow) = base.addingReportingOverflow(offset)
                guard !overflow, target >= 0, target <= size else { return Int64(ARCHIVE_FATAL) }
                position = target
                return target
            }
        }

        func finish() throws { try Self.check(archive_read_close(handle), handle: handle, input: input) }

        func next() throws -> Metadata? {
            try Task.checkCancellation()
            var entry: OpaquePointer?
            let status = archive_read_next_header(handle, &entry)
            try input?.takeUnretainedValue().rethrowReadError()
            if archive_read_has_encrypted_entries(handle) > 0 ||
                entry.map({ archive_entry_is_encrypted($0) > 0 }) == true {
                throw ArchiveOpenError.encryptedArchive
            }
            if status == ARCHIVE_EOF { return nil }
            try Self.check(status, handle: handle)
            guard let entry,
                  let pathBytes = archive_entry_pathname_utf8(entry) ?? archive_entry_pathname(entry),
                  let path = String(validatingCString: pathBytes) else {
                throw ArchiveOpenError.corruptedArchive
            }
            let kind: ArchiveEntry.Kind
            if archive_entry_hardlink(entry) != nil {
                kind = .hardlink
            } else if archive_entry_symlink(entry) != nil {
                kind = .symlink
            } else {
                switch UInt32(archive_entry_filetype(entry)) {
                case UInt32(Darwin.S_IFREG): kind = .file
                case UInt32(Darwin.S_IFDIR): kind = .directory
                case UInt32(Darwin.S_IFLNK): kind = .symlink
                default: kind = .other
                }
            }
            let size = archive_entry_size(entry)
            guard size >= 0 else { throw ArchiveOpenError.corruptedArchive }
            if kind == .file, archive_entry_size_is_set(entry) == 0 { throw ArchiveOpenError.unsupportedArchive }
            return Metadata(path: path, kind: kind, size: UInt64(size))
        }

        func advancePast(size: UInt64, limits: ArchiveOpenLimits) throws {
            if format == .rar5 {
                // RAR5 native skip mode disables its output-vs-declared-size check.
                try consume(size: size, maxOutputBytes: limits.maxEntryBytes, limits: limits) { _, _ in }
            } else {
                try Self.check(archive_read_data_skip(handle), handle: handle, input: input)
            }
        }

        func read(size: UInt64, maxOutputBytes: UInt64, limits: ArchiveOpenLimits) throws -> Data {
            var data = Data()
            try consume(size: size, maxOutputBytes: maxOutputBytes, limits: limits) { chunk, count in
                data.append(contentsOf: chunk.prefix(count))
            }
            return data
        }

        private func consume(
            size: UInt64, maxOutputBytes: UInt64, limits: ArchiveOpenLimits, onChunk: ([UInt8], Int) -> Void
        ) throws {
            var outputBytes: UInt64 = 0
            while true {
                try Task.checkCancellation()
                let count = chunk.withUnsafeMutableBytes {
                    archive_read_data(handle, $0.baseAddress, $0.count)
                }
                try input?.takeUnretainedValue().rethrowReadError()
                if count < 0 { throw Self.failure(handle, readingData: true) }
                if count == 0 { break }
                guard count <= chunk.count else { throw ArchiveReadError.corruptedEntry }
                outputBytes += UInt64(count)
                try ArchiveEntrySecurity.checkOutputSize(
                    outputBytes, declared: size, callerLimit: maxOutputBytes, limits: limits
                )
                onChunk(chunk, count)
            }
            guard outputBytes == size else { throw ArchiveReadError.corruptedEntry }
        }

        private static func check(_ status: Int32, handle: OpaquePointer, input: Unmanaged<SevenZipInput>? = nil) throws {
            try input?.takeUnretainedValue().rethrowReadError()
            guard status == ARCHIVE_OK else { throw failure(handle, readingData: false) }
        }

        private static func failure(_ handle: OpaquePointer, readingData: Bool) -> Error {
            let message = archive_error_string(handle).map { String(cString: $0).lowercased() } ?? ""
            // Some codecs fail on encrypted headers before libarchive can return an entry.
            if archive_read_has_encrypted_entries(handle) > 0 || message.contains("passphrase") ||
                message.contains("encrypt") || message.contains("crypto codec") {
                return ArchiveOpenError.encryptedArchive
            }
            if message.contains("unsupported") || message.contains("not supported") ||
                message.contains("support unavailable") {
                return ArchiveOpenError.unsupportedArchive
            }
            if readingData { return ArchiveReadError.corruptedEntry }
            return ArchiveOpenError.corruptedArchive
        }
    }
}
#endif
