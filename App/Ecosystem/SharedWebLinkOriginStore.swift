import CryptoKit
import Foundation
import OSLog
import ReaderCore

@MainActor
enum SharedWebLinkOriginStore {
    private static let maximumBytes = 2 * 1024 * 1024
    private static let logger = Logger(subsystem: "com.local.textview", category: "share-inbox")

    static func matches(_ id: UUID, data: Data) -> Bool {
        guard let expected = try? read(at: fileURL(create: false))[id.uuidString] else { return false }
        let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return expected == actual
    }

    static func record(_ id: UUID, sha256: String) {
        let normalized = sha256.lowercased()
        guard CloudSyncBookKey.assetFileName(contentSHA256: normalized, fileExtension: "html") != nil else { return }
        update(create: true) { entries in
            entries[id.uuidString] = normalized
        }
    }

    static func remove(_ deleted: Set<UUID>) {
        guard !deleted.isEmpty else { return }
        let keys = Set(deleted.map(\.uuidString))
        update(create: false) { entries in
            for key in keys { entries.removeValue(forKey: key) }
        }
    }

    private static func fileURL(create: Bool) throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: create)
            .appendingPathComponent("SharedWebLinkOrigins.json")
    }

    private static func read(at file: URL) throws -> [String: String] {
        guard try LibraryPaths.itemExists(file) else { return [:] }
        guard let data = SharedEcosystemStore.readRegularFile(file, maximumBytes: maximumBytes) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try JSONDecoder().decode([String: String].self, from: data)
    }

    private static func update(create: Bool, _ edit: (inout [String: String]) -> Void) {
        do {
            let file = try fileURL(create: create)
            let original = try read(at: file)
            var entries = original
            edit(&entries)
            guard entries != original else { return }
            let encoded = try JSONEncoder().encode(entries)
            guard encoded.count <= maximumBytes else { throw CocoaError(.fileWriteOutOfSpace) }
            try encoded.write(
                to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
        } catch {
            logger.error("Could not update shared web link origins: \(error.localizedDescription, privacy: .private)")
        }
    }
}
