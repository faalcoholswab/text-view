import CryptoKit
import Foundation
import ReaderCore
import TextEngine

/// Remembers which words cannot be in a public book so a later search skips opening it.
enum LibrarySearchSignatureStore {
    static let directoryName = "LibrarySearchSignatures"
    static let fileExtension = "signature"
    private static let maxCacheBytes = 128 * 1_024 * 1_024
    private static let lock = NSLock()

    static func covers(_ book: Book) -> Bool {
        guard !book.isSecretVault, book.storageMode == .copied else { return false }
        switch book.format {
        case .html, .comicArchive: return false
        case .plainText, .epub, .pdf, .markdown, .mobi, .fb2, .docx: return true
        }
    }

    static func load(for book: Book, file: FileIdentity) -> SearchSignature? {
        guard covers(book) else { return nil }
        return lock.withLock {
            guard PublicBookCacheFence.allowsPublication(for: book.id),
                  let url = try? location(of: book.id, create: false),
                  (try? CacheDiskPath.exists(url, as: .regularFile)) == true,
                  let data = try? Data(contentsOf: url) else { return nil }
            let key = key(for: book, file: file)
            guard data.starts(with: key) else { return nil }
            return SearchSignature(data: Data(data.dropFirst(key.count)))
        }
    }

    static func save(_ signature: SearchSignature, for book: Book, file: FileIdentity, at source: URL) {
        guard covers(book) else { return }
        lock.withLock {
            // A vault move or deletion takes the source away before its fence lifts.
            guard PublicBookCacheFence.allowsPublication(for: book.id), (try? FileIdentity(of: source)) == file,
                  let url = try? location(of: book.id, create: true) else { return }
            try? (key(for: book, file: file) + signature.data).write(to: url, options: [.atomic, .completeFileProtection])
        }
    }

    static func remove(_ ids: Set<UUID>) throws {
        try lock.withLock {
            for id in ids { try CacheDiskPath.removeIfPresent(location(of: id, create: false), as: .regularFile) }
        }
    }

    static func prune(keeping ids: Set<UUID>) {
        lock.withLock {
            var kept: [(url: URL, date: Date, size: Int)] = []
            for entry in entries() {
                let id = UUID(uuidString: entry.url.deletingPathExtension().lastPathComponent)
                if let id, ids.contains(id) { kept.append(entry) } else { try? FileManager.default.removeItem(at: entry.url) }
            }
            var total = kept.reduce(0) { $0 + $1.size }
            for entry in kept.sorted(by: { $0.date < $1.date }) where total > maxCacheBytes {
                guard (try? FileManager.default.removeItem(at: entry.url)) != nil else { continue }
                total -= entry.size
            }
        }
    }

    static func clearCache() throws {
        try lock.withLock {
            for entry in entries() { try FileManager.default.removeItem(at: entry.url) }
        }
    }

    // Folding follows the system's Unicode tables, so an iOS update invalidates earlier signatures.
    private static func key(for book: Book, file: FileIdentity) -> Data {
        let parts = [
            "\(SearchSignature.formatVersion)", "\(ConvertedBookStore.converterVersion)",
            ProcessInfo.processInfo.operatingSystemVersionString, book.id.uuidString, book.format.rawValue,
            book.preferredEncodingID ?? "", file.cacheKey
        ]
        return Data(SHA256.hash(data: Data(parts.joined(separator: "|").utf8)))
    }

    private static func location(of id: UUID, create: Bool) throws -> URL {
        try directory(create: create).appendingPathComponent(id.uuidString).appendingPathExtension(fileExtension)
    }

    private static func directory(create: Bool) throws -> URL {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            throw CocoaError(.fileReadUnknown)
        }
        let directory = caches.appendingPathComponent(directoryName, isDirectory: true)
        if create { try CacheDiskPath.createDirectory(directory) }
        return directory
    }

    private static func entries() -> [(url: URL, date: Date, size: Int)] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        guard let directory = try? directory(create: false), let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys)
        ) else { return [] }
        return files.compactMap { url in
            guard url.pathExtension == fileExtension, let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true else { return nil }
            return (url, values.contentModificationDate ?? .distantPast, values.fileSize ?? 0)
        }
    }
}
