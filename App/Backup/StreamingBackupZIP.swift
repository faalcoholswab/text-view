import Darwin
import Foundation
import libarchive

/// The package reader validates the central directory and manifest. The app's existing
/// native ZIP codec can also read a member to EOF in chunks (including its CRC check)
/// without allocating a Data value the size of the book.
final class StreamingBackupZIP {
    private let fd: Int32
    private let reader: OpaquePointer
    private static let chunkSize = 64 * 1024
    private static let progressStep: UInt64 = 1 << 20
    private static let capacityCheckInterval: UInt64 = 64 << 20

    init(url: URL) throws {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw FullBackupError.invalidArchive }
        guard let reader = archive_read_new() else {
            _ = Darwin.close(fd)
            throw FullBackupError.invalidArchive
        }
        guard archive_read_support_filter_none(reader) == ARCHIVE_OK,
              archive_read_support_format_zip_seekable(reader) == ARCHIVE_OK,
              archive_read_open_fd(reader, fd, Self.chunkSize) == ARCHIVE_OK else {
            _ = archive_read_free(reader)
            _ = Darwin.close(fd)
            throw FullBackupError.invalidArchive
        }
        self.fd = fd
        self.reader = reader
    }

    deinit {
        _ = archive_read_free(reader)
        _ = Darwin.close(fd)
    }

    func next() throws -> (path: String, size: UInt64)? {
        try Task.checkCancellation()
        var entry: OpaquePointer?
        let status = archive_read_next_header(reader, &entry)
        if status == ARCHIVE_EOF { return nil }
        guard status == ARCHIVE_OK, let entry,
              archive_entry_is_encrypted(entry) == 0,
              archive_entry_hardlink(entry) == nil, archive_entry_symlink(entry) == nil,
              UInt32(archive_entry_filetype(entry)) == UInt32(Darwin.S_IFREG),
              archive_entry_size_is_set(entry) != 0, archive_entry_size(entry) >= 0,
              let name = archive_entry_pathname_utf8(entry) ?? archive_entry_pathname(entry),
              let path = String(validatingCString: name) else { throw FullBackupError.invalidArchive }
        return (path, UInt64(archive_entry_size(entry)))
    }

    func skip() throws {
        guard archive_read_data_skip(reader) == ARCHIVE_OK else { throw FullBackupError.invalidArchive }
    }

    func extract(
        to url: URL, size: UInt64, authorization: VaultAuthorization? = nil, progress: (UInt64) -> Void
    ) throws {
        let directory = url.deletingLastPathComponent()
        var budget = try BackupStorageBudget.availableBytes(in: directory)
        guard size <= budget else { throw FileImportError.insufficientStorage }
        try authorization?.check()
        let outputFD = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard outputFD >= 0 else {
            let code = errno
            if code == ENOSPC || code == EDQUOT { throw FileImportError.insufficientStorage }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        let output = FileHandle(fileDescriptor: outputFD, closeOnDealloc: true)
        var completed = false
        defer {
            if !completed {
                try? output.close()
                try? FileManager.default.removeItem(at: url)
            }
        }
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
        var chunk = Data(count: Self.chunkSize)
        var written: UInt64 = 0
        // `budget` was measured when `measuredAt` bytes were already on disk.
        var measuredAt: UInt64 = 0
        var lastUpdate: UInt64 = 0
        var nextCapacityCheck = Self.capacityCheckInterval
        while true {
            try Task.checkCancellation()
            try authorization?.check()
            let count = chunk.withUnsafeMutableBytes { bytes in
                archive_read_data(reader, bytes.baseAddress, bytes.count)
            }
            guard count >= 0, count <= chunk.count, UInt64(count) <= size - written else {
                throw FullBackupError.invalidArchive
            }
            if count == 0 { break }
            let byteCount = UInt64(count)
            let sinceMeasure = written - measuredAt
            guard sinceMeasure <= budget, byteCount <= budget - sinceMeasure else {
                throw FileImportError.insufficientStorage
            }
            if written + byteCount >= nextCapacityCheck {
                budget = try BackupStorageBudget.availableBytes(in: directory)
                measuredAt = written
                guard size - written <= budget else { throw FileImportError.insufficientStorage }
                nextCapacityCheck = written + byteCount + Self.capacityCheckInterval
            }
            // The token may have been revoked during decompression or the capacity check.
            try Task.checkCancellation()
            try authorization?.check()
            do {
                try output.write(contentsOf: chunk.prefix(count))
            } catch let error as NSError where BackupStorageBudget.isOutOfSpace(error) {
                throw FileImportError.insufficientStorage
            }
            written += UInt64(count)
            if written - lastUpdate >= Self.progressStep {
                progress(written)
                lastUpdate = written
            }
        }
        guard written == size else { throw FullBackupError.invalidArchive }
        try authorization?.check()
        do {
            try output.close()
        } catch let error as NSError where BackupStorageBudget.isOutOfSpace(error) {
            throw FileImportError.insufficientStorage
        }
        completed = true
    }

    func finish() throws {
        guard archive_read_close(reader) == ARCHIVE_OK else { throw FullBackupError.invalidArchive }
    }
}
