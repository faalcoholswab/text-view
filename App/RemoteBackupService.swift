import Foundation
import ReaderCore
@_spi(FullLibraryBackup) import RemoteKit

extension FullLibraryBackup.FinalizedArchive: FinalizedWebDAVArchive {
    var archiveFileURL: URL { workspace.archive }
}

enum RemoteBackupService {
    private static let maxBytes = 32 * 1024 * 1024
    static let archiveName = WebDAVClient.archiveFileName
    static let incompleteArchiveName = WebDAVClient.incompleteArchiveFileName

    static func upload(_ snapshot: LibraryBackupSnapshot, to server: RemoteServer, servers: RemoteServerStore) async throws {
        let client = try await webDAVClient(for: server, servers: servers)
        let data = try await process { try snapshot.encodedJSON() }
        guard data.count <= maxBytes else { throw BackupError.tooLarge }
        try await client.uploadBackup(data, on: server)
    }

    static func download(from server: RemoteServer, servers: RemoteServerStore) async throws -> LibraryBackupSnapshot {
        let client = try await webDAVClient(for: server, servers: servers)
        let data = try await client.downloadBackup(on: server, maxBytes: maxBytes)
        return try await process { try LibraryBackupSnapshot.decode(fromJSON: data) }
    }

    /// An archive that skipped any book file is published under `incompleteArchiveName`, so it
    /// never replaces the latest complete backup. Returns the published name.
    @discardableResult
    static func uploadArchive(
        _ archive: FullLibraryBackup.FinalizedArchive, to server: RemoteServer, servers: RemoteServerStore,
        progress: @escaping BackupProgressHandler
    ) async throws -> String {
        let client = try await webDAVClient(for: server, servers: servers)
        let name = WebDAVClient.archiveFileName(isComplete: archive.skipped == 0)
        try await client.uploadFinalizedArchive(archive, named: name, on: server) { sent, total in
            progress(BackupProgress(completed: sent, total: total))
        }
        return name
    }

    /// `alternateUnchecked`: a partial canonical backup was chosen because the other generation could
    /// not be downloaded or read, so a newer backup may exist on the server.
    static func downloadArchive(
        from server: RemoteServer, servers: RemoteServerStore, progress: @escaping BackupProgressHandler
    ) async throws -> (preview: FullBackupPreview, alternateUnchecked: Bool) {
        let client = try await webDAVClient(for: server, servers: servers)
        let primary = try BackupWorkspace()
        let alternate = try BackupWorkspace()
        var previews: [URL: FullBackupPreview] = [:]
        // A complete backup wins, else the newer partial. The canonical file may itself be partial
        // (written by an older version), so its manifest decides whether the other one is fetched.
        let chosen = try await client.downloadLatestArchive(
            on: server, to: primary.archive, alternateFileURL: alternate.archive,
            maxBytes: FullLibraryBackup.maxArchiveBytes,
            progress: { value in
                progress(BackupProgress(completed: value.receivedBytes, total: value.expectedBytes))
            },
            inspect: { url in
                let workspace = url == primary.archive ? primary : alternate
                try FileManager.default.setAttributes(
                    [.protectionKey: FileProtectionType.complete], ofItemAtPath: workspace.archive.path
                )
                let preview = try await process { try FullLibraryBackup.inspect(workspace) }
                previews[url] = preview
                return WebDAVClient.ArchiveSummary(
                    isComplete: preview.snapshot.isCompleteArchive, exportedAt: preview.snapshot.exportedAt
                )
            }
        )
        guard let preview = previews[chosen.fileURL] else { throw FullBackupError.invalidArchive }
        return (preview, chosen.alternateUnchecked)
    }

    private static func webDAVClient(for server: RemoteServer, servers: RemoteServerStore) async throws -> WebDAVClient {
        try Task.checkCancellation()
        guard server.kind == .webDAV, let client = try await servers.makeLibrary(for: server) as? WebDAVClient else {
            throw BackupError.webDAVRequired
        }
        return client
    }

    private static func process<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            return try body()
        }
        return try await withTaskCancellationHandler {
            let result = try await worker.value
            try Task.checkCancellation()
            return result
        } onCancel: {
            worker.cancel()
        }
    }

    enum BackupError: LocalizedError {
        case webDAVRequired, tooLarge

        var errorDescription: String? {
            switch self {
            case .webDAVRequired: return String(localized: "NAS 백업은 WebDAV 서버에서만 사용할 수 있어요.")
            case .tooLarge: return String(localized: "백업 파일이 32MB를 넘어 올릴 수 없어요.")
            }
        }
    }
}
