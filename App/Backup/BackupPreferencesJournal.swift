import Foundation
import ReaderCore

enum BackupPreferencesError: LocalizedError {
    case saveFailed
    case previousPending

    var errorDescription: String? {
        switch self {
        case .saveFailed:
            return String(localized: "서재 목록은 복원했지만 설정이나 읽기 통계를 저장하지 못했어요. 앱을 다시 열면 자동으로 다시 적용해요.")
        case .previousPending:
            return String(localized: "이전 복원의 설정·통계가 아직 적용되지 않았어요. '설정·통계 다시 적용'을 먼저 눌러 주세요.")
        }
    }
}

/// Durable write-ahead journal for restored settings and reading stats. Written before the
/// SwiftData commit and cleared only after both stores acknowledge disk persistence.
struct BackupPreferencesJournal: Codable, Sendable {
    let id: UUID
    let viewerSettings: ViewerSettings?
    let readingStats: ReadingStats?
    let readingStatsProvenance: ReadingStatsBackupProvenance?
    let preservePrivateReadingStats: Bool?

    init(
        id: UUID, viewerSettings: ViewerSettings?, readingStats: ReadingStats?,
        readingStatsProvenance: ReadingStatsBackupProvenance? = nil, preservePrivateReadingStats: Bool? = nil
    ) {
        self.id = id
        self.viewerSettings = viewerSettings
        self.readingStats = readingStats
        self.readingStatsProvenance = readingStatsProvenance
        self.preservePrivateReadingStats = preservePrivateReadingStats
    }

    private static let directoryName = "LibraryBackupPreferences"
    private static let fileName = "pending.json"

    static func fileURL(create: Bool) throws -> URL {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: create
        ).resolvingSymlinksInPath().standardizedFileURL
        var directory = support.appendingPathComponent(directoryName, isDirectory: true)
        guard directory.resolvingSymlinksInPath().path == directory.path else { throw FullBackupError.invalidArchive }
        if create {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
        }
        return directory.appendingPathComponent(fileName)
    }

    static func write(_ journal: Self) throws {
        let url = try fileURL(create: true)
        let data = try JSONEncoder().encode(journal)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func read() throws -> Self? {
        let url = try fileURL(create: false)
        guard try LibraryPaths.itemExists(url) else { return nil }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }

    /// Removes the journal regardless of its contents.
    static func discard() throws {
        let url = try fileURL(create: false)
        guard try LibraryPaths.itemExists(url) else { return }
        try FileManager.default.removeItem(at: url)
    }

    static func clear(matching id: UUID) throws {
        let url = try fileURL(create: false)
        guard try LibraryPaths.itemExists(url) else { return }
        if let current = try? JSONDecoder().decode(Self.self, from: Data(contentsOf: url)), current.id != id {
            return
        }
        try FileManager.default.removeItem(at: url)
    }
}
