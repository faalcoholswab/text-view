import Foundation
import os
import ReaderCore

enum ImportTransactions {
    private static let active = OSAllocatedUnfairLock(initialState: Set<UUID>())

    /// Begin before creating any staged file, and end only after the import stops using it.
    static func begin() -> UUID {
        let id = UUID()
        active.withLock { _ = $0.insert(id) }
        return id
    }

    static func end(_ id: UUID) {
        active.withLock { _ = $0.remove(id) }
    }

    static func isActive(_ id: UUID) -> Bool {
        active.withLock { $0.contains(id) }
    }
}

struct ImportJournal: Codable, Equatable, Sendable {
    let transaction: UUID
    let bookID: UUID
    let replacesMissing: Bool
    let originalFilename: String
    let title: String
    let extensionName: String
    let size: UInt64
    // Older pending journals lack a digest and cannot prove ownership.
    let sha256: Data?
    let addedAt: Date
    let effectiveFormat: BookFormat?

    init(
        transaction: UUID, bookID: UUID, replacesMissing: Bool, originalFilename: String,
        title: String, extensionName: String, size: UInt64, sha256: Data?, addedAt: Date,
        effectiveFormat: BookFormat? = nil
    ) {
        self.transaction = transaction
        self.bookID = bookID
        self.replacesMissing = replacesMissing
        self.originalFilename = originalFilename
        self.title = title
        self.extensionName = extensionName
        self.size = size
        self.sha256 = sha256
        self.addedAt = addedAt
        self.effectiveFormat = effectiveFormat
    }

    private var format: BookFormat {
        if let effectiveFormat { return effectiveFormat }
        let detected = BookFormat(importableExtension: extensionName)
        return detected == .markdown ? .plainText : detected ?? .plainText
    }

    var book: Book {
        let series = FilenameSeriesParser.parse(originalFilename)
        return Book(
            id: bookID, title: title, format: format,
            relativePath: "Library/\(bookID.uuidString).\(extensionName)",
            fileSizeBytes: size, addedAt: addedAt,
            contentSHA256: sha256.map { $0.map { String(format: "%02x", $0) }.joined() },
            seriesTitle: series?.seriesTitle, seriesIndex: series.flatMap { $0.volumeNumber.isFinite ? $0.volumeNumber : nil }
        )
    }

    func part(in incoming: URL) -> URL {
        Self.stagingFile(for: transaction, in: incoming)
    }

    static func stagingFile(for transaction: UUID, in incoming: URL) -> URL {
        incoming.appendingPathComponent(transaction.uuidString + ".part")
    }

    func metadata(in incoming: URL) -> URL {
        Self.metadataFile(for: transaction, in: incoming)
    }

    static func metadataFile(for transaction: UUID, in incoming: URL) -> URL {
        incoming.appendingPathComponent(transaction.uuidString + ".json")
    }

    func matches(_ file: URL) throws -> Bool {
        guard let sha256 else { return false }
        return try FileDigest.sha256(at: file, byteCount: size) == sha256
    }

    func matches(_ content: ImportContentValidator.VerifiedContent) -> Bool {
        size == content.identity.size && sha256 == content.digest
    }

    func candidate(destination: URL, incoming: URL, staging: URL) throws -> URL {
        if try LibraryPaths.itemExists(destination) { return destination }
        let privatePart = part(in: staging)
        return try LibraryPaths.itemExists(privatePart) ? privatePart : part(in: incoming)
    }

    // Recheck this off-writer result under coordination before acting on it.
    func verifiedIdentity(at file: URL) throws -> FileIdentity {
        guard let before = try FileIdentity(of: file), try matches(file),
              try FileIdentity(of: file) == before else { throw FileImportError.recoveryConflict(bookID) }
        return before
    }

    func discard() {
        guard let incoming = try? LibraryPaths.incoming(create: false) else { return }
        if let staging = try? LibraryPaths.privateStaging(create: false) {
            Self.removeRegularFile(part(in: staging))
        }
        Self.removeRegularFile(part(in: incoming))
        Self.removeRegularFile(metadata(in: incoming))
    }

    static func read(_ file: URL, transaction: UUID) throws -> ImportJournal {
        guard let size = try LibraryPaths.regularSize(file), size > 0, size <= 16_384 else {
            throw FileImportError.invalidFile
        }
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        let data = try reader.read(upToCount: 16_385) ?? Data()
        guard data.count <= 16_384 else { throw FileImportError.invalidFile }
        let journal = try JSONDecoder().decode(Self.self, from: data)
        guard journal.transaction == transaction, journal.size > 0,
              journal.format.acceptsStoredExtension(journal.extensionName) else {
            throw FileImportError.invalidFile
        }
        return journal
    }

    static func transaction(at file: URL, extensionName: String) -> UUID? {
        guard file.pathExtension == extensionName,
              let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
              file.lastPathComponent == "\(id.uuidString).\(extensionName)" else { return nil }
        return id
    }

    static func removeRegularFile(_ file: URL) {
        if (try? LibraryPaths.regularSize(file)) != nil { try? FileManager.default.removeItem(at: file) }
    }
}
