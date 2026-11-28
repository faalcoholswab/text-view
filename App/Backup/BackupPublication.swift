import Darwin
import Foundation
import ReaderCore

/// Until SwiftData saves, a published file is a second link to the protected staged inode.
/// This makes rollback safe even after a process exit: never remove an unrelated file at the path.
struct BackupPublication: Codable, Sendable {
    let book: Book
    let stagedName: String

    private static let journalName = "publication.json"

    func publish(_ file: PreparedFullBackup.File) throws {
        guard try FileIdentity(of: file.url) == file.identity else { throw FullBackupError.invalidArchive }
        if book.isSecretVault {
            _ = try LibraryPaths.secretDirectory(create: true)
        } else {
            _ = try LibraryPaths.directory(create: true)
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: file.url.path
            )
        }
        let destination = try BookFileAccess.managedURL(for: book)
        guard Darwin.link(file.url.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func removeUncommitted(in directory: URL) throws {
        guard !stagedName.contains("/"), let id = UUID(uuidString: (stagedName as NSString).deletingPathExtension),
              stagedName == "\(id.uuidString).\(URL(fileURLWithPath: book.relativePath).pathExtension)" else {
            throw FullBackupError.invalidArchive
        }
        let staged = directory.appendingPathComponent(stagedName)
        let destination = try BookFileAccess.managedURL(for: book)
        if let source = try FileIdentity(of: staged), let published = try FileIdentity(of: destination),
           published.matchesAfterRename(source) {
            try FileManager.default.removeItem(at: destination)
        }
    }

    static func write(_ items: [Self], in directory: URL) throws {
        try JSONEncoder().encode(items).write(
            to: directory.appendingPathComponent(journalName), options: [.atomic, .completeFileProtection]
        )
    }

    static func read(in directory: URL) throws -> [Self]? {
        let url = directory.appendingPathComponent(journalName)
        guard try LibraryPaths.itemExists(url) else { return nil }
        return try JSONDecoder().decode([Self].self, from: Data(contentsOf: url))
    }

    static func hasJournal(in directory: URL) -> Bool {
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(journalName).path)
    }

    static func clearJournal(in directory: URL) {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(journalName))
    }
}
