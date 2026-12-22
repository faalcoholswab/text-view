import CryptoKit
import Darwin
import Foundation

// Change time is kernel-maintained even when a writer restores the old modification time.
struct FileIdentity: Equatable, Sendable {
    let size: UInt64
    private let inode: UInt64
    private let device: Int32
    private let modifiedSeconds: Int
    private let modifiedNanoseconds: Int
    private let changedSeconds: Int
    private let changedNanoseconds: Int

    init?(of url: URL) throws {
        var attributes = stat()
        guard Darwin.lstat(url.path, &attributes) == 0 else {
            let code = errno
            if code == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        guard attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { return nil }
        size = UInt64(attributes.st_size)
        inode = attributes.st_ino
        device = attributes.st_dev
        modifiedSeconds = attributes.st_mtimespec.tv_sec
        modifiedNanoseconds = attributes.st_mtimespec.tv_nsec
        changedSeconds = attributes.st_ctimespec.tv_sec
        changedNanoseconds = attributes.st_ctimespec.tv_nsec
    }

    var cacheKey: String {
        [Int64(clamping: size), Int64(bitPattern: inode), Int64(device), Int64(modifiedSeconds), Int64(modifiedNanoseconds),
         Int64(changedSeconds), Int64(changedNanoseconds)].map(String.init).joined(separator: ".")
    }

    // rename(2) may update the change time.
    func matchesAfterRename(_ other: FileIdentity) -> Bool {
        size == other.size && inode == other.inode && device == other.device
            && modifiedSeconds == other.modifiedSeconds && modifiedNanoseconds == other.modifiedNanoseconds
    }
}

enum FileDigest {
    static func sha256(at url: URL, byteCount: UInt64, allowCancellation: Bool = true) throws -> Data? {
        guard let before = try FileIdentity(of: url), before.size == byteCount else { return nil }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var remaining = byteCount
        var hash = SHA256()
        while true {
            if allowCancellation { try Task.checkCancellation() }
            guard let block = try handle.read(upToCount: 256 * 1024), !block.isEmpty else { break }
            let count = UInt64(block.count)
            guard count <= remaining else { return nil }
            hash.update(data: block)
            remaining -= count
        }
        guard remaining == 0, try FileIdentity(of: url) == before else { return nil }
        return Data(hash.finalize())
    }
}
