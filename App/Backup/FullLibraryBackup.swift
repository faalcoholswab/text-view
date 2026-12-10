import ArchiveKit
import CryptoKit
import Darwin
import Foundation
import os
import ReaderCore
import TextEngine

struct BackupProgress: Sendable {
    let completed: UInt64
    let total: UInt64?

    var fraction: Double? {
        guard let total, total > 0 else { return nil }
        return min(1, Double(completed) / Double(total))
    }
}

typealias BackupProgressHandler = @Sendable (BackupProgress) -> Void

final class BackupProgressCoalescer: Sendable {
    private struct State: Sendable {
        var latest: BackupProgress?
        var scheduled = false
        var active = true
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let deliver: @MainActor @Sendable (BackupProgress) -> Void

    init(_ deliver: @escaping @MainActor @Sendable (BackupProgress) -> Void) {
        self.deliver = deliver
    }

    func emit(_ value: BackupProgress) {
        let shouldSchedule = state.withLock { state -> Bool in
            guard state.active else { return false }
            state.latest = value
            guard !state.scheduled else { return false }
            state.scheduled = true
            return true
        }
        guard shouldSchedule else { return }
        let deliver = self.deliver
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            let next = self.state.withLock { state -> BackupProgress? in
                state.scheduled = false
                guard state.active else { return nil }
                return state.latest
            }
            if let next { deliver(next) }
        }
    }

    func stop() {
        state.withLock {
            $0.active = false
            $0.latest = nil
        }
    }
}

enum BackupStorageBudget {
    static let reserveBytes: UInt64 = 64 << 20

    static func availableBytes(in directory: URL) throws -> UInt64 {
        var uncached = directory
        uncached.removeAllCachedResourceValues()
        let values = try uncached.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let capacity = values.volumeAvailableCapacityForImportantUsage, capacity > Int64(reserveBytes) else {
            throw FileImportError.insufficientStorage
        }
        return UInt64(capacity) - reserveBytes
    }

    static func isOutOfSpace(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError { return true }
        if error.domain == NSPOSIXErrorDomain && (error.code == Int(ENOSPC) || error.code == Int(EDQUOT)) { return true }
        return (error.userInfo[NSUnderlyingErrorKey] as? NSError).map(isOutOfSpace) ?? false
    }
}

enum FullBackupError: LocalizedError {
    case invalidArchive, tooLarge, rollbackFailed(any Error)

    var errorDescription: String? {
        switch self {
        case .invalidArchive: return String(localized: "전체 백업의 목록이나 책 파일이 올바르지 않아요.")
        case .tooLarge: return String(localized: "전체 백업의 파일 수 또는 크기 한도를 넘었어요.")
        case .rollbackFailed: return String(localized: "복원한 내용을 저장하지 못했고 일부 임시 책 파일을 정리하지 못했어요. 기존 서재 목록은 유지됐어요.")
        }
    }
}

final class BackupWorkspace: Sendable {
    let directory: URL
    private let registeredRestore: String?

    private static let activeRestores = OSAllocatedUnfairLock(initialState: Set<String>())
    private static let temporaryPrefix = "BackupWorkspace-"
    private static let archiveName = "TextView-백업.tvbackup"
    fileprivate static let sourceCopyName = "source.part"

    static func isActiveRestore(_ directory: URL) -> Bool {
        let name = directory.lastPathComponent
        return activeRestores.withLock { $0.contains(name) }
    }

    static func removeLeftovers(createdBefore processStart: Date) {
        FileManager.default.removeTemporaryItems(createdBefore: processStart) { item in
            let name = item.lastPathComponent
            if name.hasPrefix(temporaryPrefix) {
                let suffix = String(name.dropFirst(temporaryPrefix.count))
                guard UUID(uuidString: suffix) != nil,
                      let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      values.isDirectory == true, values.isSymbolicLink != true else { return false }
                return !BackupPublication.hasJournal(in: item)
            }
            return UUID(uuidString: name) != nil && holdsOnlyLegacyArtifacts(item)
        }
    }

    private static func holdsOnlyLegacyArtifacts(_ directory: URL) -> Bool {
        guard let dirValues = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              dirValues.isDirectory == true, dirValues.isSymbolicLink != true,
              let entries = try? FileManager.default.contentsOfDirectory(
                  at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
              ) else { return false }
        let names = entries.map(\.lastPathComponent)
        return names.contains(where: isLegacyArtifact)
            && entries.allSatisfy { entry in
                let name = entry.lastPathComponent
                guard name == sourceCopyName || isLegacyArtifact(name),
                      let values = try? entry.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else {
                    return false
                }
                return values.isRegularFile == true && values.isSymbolicLink != true
            }
    }

    private static func isLegacyArtifact(_ entry: String) -> Bool {
        entry == archiveName || (entry.hasPrefix(".archivekit-") && entry.hasSuffix(".tmp")
            && UUID(uuidString: String(entry.dropFirst(12).dropLast(4))) != nil)
    }

    init(forRestore: Bool = false) throws {
        let parent = forRestore ? try Self.restoreRoot(create: true)
            : FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let name = forRestore ? UUID().uuidString : Self.temporaryPrefix + UUID().uuidString
        let url = parent.appendingPathComponent(name, isDirectory: true)
        // Registered before the folder exists, so a concurrent cleanup can never see it unowned.
        if forRestore { _ = Self.activeRestores.withLock { $0.insert(name) } }
        do {
            try FileManager.default.createDirectory(
                at: url, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete]
            )
        } catch {
            if forRestore { _ = Self.activeRestores.withLock { $0.remove(name) } }
            throw error
        }
        directory = url
        registeredRestore = forRestore ? name : nil
    }

    deinit {
        if !BackupPublication.hasJournal(in: directory) {
            try? FileManager.default.removeItem(at: directory)
        }
        if let registeredRestore { _ = Self.activeRestores.withLock { $0.remove(registeredRestore) } }
    }

    static func restoreRoot(create: Bool) throws -> URL {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: create
        ).resolvingSymlinksInPath().standardizedFileURL
        var root = support.appendingPathComponent("BackupRestoreStaging", isDirectory: true)
        guard root.resolvingSymlinksInPath().path == root.path else { throw FullBackupError.invalidArchive }
        if create {
            try FileManager.default.createDirectory(
                at: root, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700, .protectionKey: FileProtectionType.complete]
            )
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try root.setResourceValues(values)
        }
        return root
    }

    var archive: URL { directory.appendingPathComponent(Self.archiveName) }
}

extension FileManager {
    func removeTemporaryItems(createdBefore cutoff: Date, where isLeftover: (URL) -> Bool) {
        let keys: Set<URLResourceKey> = [.creationDateKey, .isSymbolicLinkKey]
        guard let items = try? contentsOfDirectory(at: temporaryDirectory, includingPropertiesForKeys: Array(keys)) else {
            return
        }
        for item in items {
            guard let values = try? item.resourceValues(forKeys: keys), values.isSymbolicLink != true,
                  let created = values.creationDate, created < cutoff, isLeftover(item) else { continue }
            try? removeItem(at: item)
        }
    }
}

struct FullBackupPlan: Sendable {
    struct Source: Sendable {
        let book: Book
        let bookmarkData: Data?
    }

    let snapshot: LibraryBackupSnapshot
    let sources: [Source]

    var estimatedBytes: UInt64 {
        var total: UInt64 = 0
        for source in sources {
            let (next, overflow) = total.addingReportingOverflow(source.book.fileSizeBytes)
            if overflow { return .max }
            total = next
        }
        return total
    }
}

struct FullBackupPreview: Sendable {
    let workspace: BackupWorkspace
    let snapshot: LibraryBackupSnapshot
    fileprivate let identity: FileIdentity
}

struct PreparedFullBackup: Sendable {
    struct File: Sendable {
        let url: URL
        let identity: FileIdentity
        let digest: Data
        var sha256: String { TextSHA256.hex(Array(digest)) }
    }

    let workspace: BackupWorkspace
    let snapshot: LibraryBackupSnapshot
    let files: [UUID: File]
}

enum FullLibraryBackup {
    struct FinalizedArchive: Sendable {
        let workspace: BackupWorkspace
        let skipped: Int

        fileprivate init(workspace: BackupWorkspace, skipped: Int) {
            self.workspace = workspace
            self.skipped = skipped
        }
    }

    static let manifestPath = "manifest.json"
    static let maxArchiveBytes: UInt64 = (1 << 40) + (1 << 30)
    private static let maxPayloadBytes: UInt64 = 1 << 40
    private static let maxManifestBytes: UInt64 = 32 << 20
    private static let maxEntries: UInt64 = 100_001
    private static let limits = ArchiveOpenLimits(
        maxEntryCount: maxEntries, maxTotalUncompressedBytes: maxPayloadBytes + maxManifestBytes,
        maxEntryBytes: maxPayloadBytes, maxPathBytes: 128, maxPathComponents: 2,
        maxIndexNameBytes: maxEntries * 128
    )

    static func create(
        _ plan: FullBackupPlan, progress: @escaping BackupProgressHandler
    ) async throws -> FinalizedArchive {
        guard UInt64(plan.sources.count) < maxEntries, plan.estimatedBytes <= maxPayloadBytes else {
            throw FullBackupError.tooLarge
        }
        let workspace = try BackupWorkspace()
        let largestSource = plan.sources.map(\.book.fileSizeBytes).max() ?? 0
        let (peakBytes, overflow) = plan.estimatedBytes.addingReportingOverflow(largestSource)
        guard !overflow, peakBytes <= (try BackupStorageBudget.availableBytes(in: workspace.directory)) else {
            throw FileImportError.insufficientStorage
        }
        var snapshot = plan.snapshot
        let writer = try ZipArchiveWriter(destinationURL: workspace.archive)
        let copy = workspace.directory.appendingPathComponent(BackupWorkspace.sourceCopyName)
        let total = plan.estimatedBytes
        var completed: UInt64 = 0
        var missing: [LibraryBackupSnapshot.MissingBookFile] = []
        do {
            for (index, source) in plan.sources.enumerated() {
                try Task.checkCancellation()
                defer { try? FileManager.default.removeItem(at: copy) }
                do {
                    let base = completed
                    let bookSize = source.book.fileSizeBytes
                    let material = try await ImportContentValidator.offWriter {
                        try materialize(source, to: copy) { written in
                            let scaled = min(written, bookSize) * 9 / 10
                            progress(BackupProgress(completed: base + scaled, total: total))
                        }
                    }
                    let path = memberPath(for: source.book.id, extension: material.suffix)
                    let format = source.book.format
                    try await writer.addFile(at: copy, path: path,
                                             compression: format == .plainText || format == .html ? .deflate : .stored)
                    snapshot.books[index].archiveFilePath = path
                    snapshot.books[index].contentSHA256 = material.sha256
                } catch let error as BookFileAccessError {
                    let reason: LibraryBackupSnapshot.MissingBookFile.Reason
                    if case .originalChanged = error { reason = .changed } else { reason = .unavailable }
                    missing.append(.init(bookID: source.book.id, reason: reason))
                }
                completed += source.book.fileSizeBytes
                progress(BackupProgress(completed: completed, total: total))
            }
            snapshot.missingBookFiles = missing.isEmpty ? nil : missing
            let manifest = try snapshot.encodedJSON()
            guard UInt64(manifest.count) <= maxManifestBytes else { throw FullBackupError.tooLarge }
            try await writer.addData(manifest, path: manifestPath, compression: .deflate)
            try await writer.finalize()
            return FinalizedArchive(workspace: workspace, skipped: missing.count)
        } catch {
            await writer.cancel()
            if BackupStorageBudget.isOutOfSpace(error as NSError) { throw FileImportError.insufficientStorage }
            throw error
        }
    }

    private static func materialize(
        _ source: FullBackupPlan.Source, to copy: URL, progress: (UInt64) -> Void
    ) throws -> (suffix: String, sha256: String) {
        let book = source.book
        let lease = try BookFileAccess.open(book, bookmarkData: source.bookmarkData).lease
        defer { withExtendedLifetime(lease) {} }
        let suffix = lease.url.pathExtension.lowercased()
        let name = book.format.acceptsStoredExtension(suffix) ? suffix : book.format.fileExtensions[0]
        let hex: String = try CoordinatedFileRead.read(lease.url) { input, _ in
            guard let size = try? LibraryPaths.regularSize(input), size > 0 else {
                throw BookFileAccessError.originalUnavailable
            }
            guard size == book.fileSizeBytes else { throw BookFileAccessError.originalChanged }
            return try copyAndHash(input, to: copy, book: book, expectedSize: size, progress: progress)
        }
        if let previous = book.contentSHA256, previous.lowercased() != hex {
            throw BookFileAccessError.originalChanged
        }
        return (name, hex)
    }

    private static func copyAndHash(
        _ source: URL, to destination: URL, book: Book, expectedSize: UInt64, progress: (UInt64) -> Void
    ) throws -> String {
        let directory = destination.deletingLastPathComponent()
        var budget = try BackupStorageBudget.availableBytes(in: directory)
        guard expectedSize <= budget else { throw FileImportError.insufficientStorage }

        let reader: FileHandle
        do {
            reader = try FileHandle(forReadingFrom: source)
        } catch {
            // Some linked providers refuse raw open; try FileManager copy before classifying as skipped.
            do {
                try FileManager.default.copyItem(at: source, to: destination)
            } catch let copyError as NSError where BackupStorageBudget.isOutOfSpace(copyError) {
                try? FileManager.default.removeItem(at: destination)
                throw FileImportError.insufficientStorage
            } catch {
                try? FileManager.default.removeItem(at: destination)
                if book.storageMode == .linked { throw BookFileAccessError.originalUnavailable }
                throw error
            }
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: destination.path)
            guard let digest = try FileDigest.sha256(at: destination, byteCount: expectedSize) else {
                throw BookFileAccessError.originalChanged
            }
            progress(expectedSize)
            return TextSHA256.hex(Array(digest))
        }
        defer { try? reader.close() }

        let fd = Darwin.open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            let code = errno
            if code == ENOSPC || code == EDQUOT { throw FileImportError.insufficientStorage }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var complete = false
        defer {
            if !complete {
                try? output.close()
                try? FileManager.default.removeItem(at: destination)
            }
        }
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: destination.path)

        let chunkBytes = 512 * 1024
        let progressStep: UInt64 = 1 << 20
        let capacityStep: UInt64 = 64 << 20
        var hasher = SHA256()
        var written: UInt64 = 0
        var measuredAt: UInt64 = 0
        var lastProgress: UInt64 = 0
        var nextCapacityCheck = capacityStep
        while true {
            try Task.checkCancellation()
            let block: Data?
            do {
                block = try reader.read(upToCount: chunkBytes)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if book.storageMode == .linked { throw BookFileAccessError.originalUnavailable }
                throw error
            }
            guard let block, !block.isEmpty else { break }
            let count = UInt64(block.count)
            guard count <= expectedSize - written else { throw BookFileAccessError.originalChanged }
            let sinceMeasure = written - measuredAt
            guard sinceMeasure <= budget, count <= budget - sinceMeasure else {
                throw FileImportError.insufficientStorage
            }
            if written + count >= nextCapacityCheck {
                budget = try BackupStorageBudget.availableBytes(in: directory)
                measuredAt = written
                guard expectedSize - written <= budget else { throw FileImportError.insufficientStorage }
                nextCapacityCheck = written + count + capacityStep
            }
            do {
                try output.write(contentsOf: block)
            } catch let error as NSError where BackupStorageBudget.isOutOfSpace(error) {
                throw FileImportError.insufficientStorage
            }
            hasher.update(data: block)
            written += count
            if written - lastProgress >= progressStep {
                progress(written)
                lastProgress = written
            }
        }
        guard written == expectedSize else { throw BookFileAccessError.originalChanged }
        do {
            try output.close()
        } catch let error as NSError where BackupStorageBudget.isOutOfSpace(error) {
            throw FileImportError.insufficientStorage
        }
        complete = true
        progress(written)
        return TextSHA256.hex(Array(hasher.finalize()))
    }

    static func stageLocal(_ delivery: DeliveredFile) async throws -> FullBackupPreview {
        defer { FileImportService.discardDelivery(delivery) }
        return try await ImportContentValidator.offWriter {
            let workspace = try BackupWorkspace()
            try CoordinatedFileRead.read(delivery.file) { input, _ in
                guard let size = try LibraryPaths.regularSize(input), size > 0 else { throw FullBackupError.invalidArchive }
                guard size <= maxArchiveBytes else { throw FullBackupError.tooLarge }
                try StagingCopy.copy(input, to: workspace.archive, reportedSize: size, format: .plainText)
            }
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.complete], ofItemAtPath: workspace.archive.path
            )
            return try inspect(workspace)
        }
    }

    static func inspect(_ workspace: BackupWorkspace) throws -> FullBackupPreview {
        guard let identity = try FileIdentity(of: workspace.archive) else { throw FullBackupError.invalidArchive }
        guard identity.size <= maxArchiveBytes else { throw FullBackupError.tooLarge }
        let zip = try ZipArchiveReader(fileURL: workspace.archive, limits: limits)
        var entries: [String: ArchiveEntry] = [:]
        for entry in try zip.listEntries() {
            guard entry.kind == .file, entries.updateValue(entry, forKey: entry.path) == nil else {
                throw FullBackupError.invalidArchive
            }
        }
        guard let manifest = entries.removeValue(forKey: manifestPath) else { throw FullBackupError.invalidArchive }
        let data = try zip.readEntry(id: manifest.id, maxOutputBytes: maxManifestBytes)
        let snapshot = try LibraryBackupSnapshot.decode(fromJSON: data)
        guard UInt64(snapshot.books.count) < maxEntries else { throw FullBackupError.tooLarge }
        var seen = Set<UUID>()
        for book in snapshot.books {
            try Task.checkCancellation()
            guard seen.insert(book.bookID).inserted else { throw FullBackupError.invalidArchive }
            guard let path = book.archiveFilePath else { continue }
            let suffix = (path as NSString).pathExtension
            guard book.format.acceptsStoredExtension(suffix),
                  path == memberPath(for: book.bookID, extension: suffix),
                  let member = entries.removeValue(forKey: path),
                  book.fileSizeBytes > 0,
                  zip.declaredSize(id: member.id) == book.fileSizeBytes,
                  digestBytes(book.contentSHA256) != nil else { throw FullBackupError.invalidArchive }
        }
        guard entries.isEmpty, try FileIdentity(of: workspace.archive) == identity else { throw FullBackupError.invalidArchive }
        return FullBackupPreview(workspace: workspace, snapshot: snapshot, identity: identity)
    }

    static func prepare(
        _ preview: FullBackupPreview, authorization: VaultAuthorization? = nil,
        progress: @escaping BackupProgressHandler
    ) async throws -> PreparedFullBackup {
        try await ImportContentValidator.offWriter {
            try Task.checkCancellation()
            try authorization?.check()
            let workspace = try BackupWorkspace(forRestore: true)
            guard try FileIdentity(of: preview.workspace.archive) == preview.identity else { throw FullBackupError.invalidArchive }
            let books = preview.snapshot.books.filter { $0.archiveFilePath != nil }
            var pending = Dictionary(uniqueKeysWithValues: books.compactMap { book in
                book.archiveFilePath.map { ($0, book) }
            })
            var total: UInt64 = 0
            for book in books where authorization != nil || !book.isSecretVault {
                let (next, overflow) = total.addingReportingOverflow(book.fileSizeBytes)
                if overflow { throw FullBackupError.tooLarge }
                total = next
            }
            let budget = try BackupStorageBudget.availableBytes(in: workspace.directory)
            guard total <= budget else { throw FileImportError.insufficientStorage }
            var completed: UInt64 = 0
            var files: [UUID: PreparedFullBackup.File] = [:]
            let zip = try StreamingBackupZIP(url: preview.workspace.archive)
            while let member = try zip.next() {
                try authorization?.check()
                if member.path == manifestPath {
                    try zip.skip()
                    continue
                }
                guard let book = pending.removeValue(forKey: member.path), member.size == book.fileSizeBytes,
                      let digest = digestBytes(book.contentSHA256) else { throw FullBackupError.invalidArchive }
                if book.isSecretVault, authorization == nil {
                    try zip.skip()
                    continue
                }
                let file = workspace.directory.appendingPathComponent((member.path as NSString).lastPathComponent)
                // An authorized restore stops every member on relock, not only vault members.
                try zip.extract(to: file, size: member.size, authorization: authorization) { count in
                    let scaled = min(count, member.size) * 4 / 5
                    progress(BackupProgress(completed: completed + scaled, total: total))
                }
                try authorization?.check()
                let verified = try ImportContentValidator.verifyReadable(
                    file, format: book.format, expectedDigest: digest, changed: .invalidFile,
                    extractCover: false
                )
                files[book.bookID] = PreparedFullBackup.File(
                    url: file, identity: verified.identity, digest: verified.digest
                )
                completed += member.size
                progress(BackupProgress(completed: completed, total: total))
            }
            try zip.finish()
            try Task.checkCancellation()
            try authorization?.check()
            guard pending.isEmpty, try FileIdentity(of: preview.workspace.archive) == preview.identity else {
                throw FullBackupError.invalidArchive
            }
            return PreparedFullBackup(workspace: workspace, snapshot: preview.snapshot, files: files)
        }
    }

    // Hold security scope so the writer can recheck a linked original's identity at commit.
    struct LocalFileCheck: Sendable {
        let identity: FileIdentity
        let digest: Data
        let bookmarkData: Data?
        let lease: BookFileAccess.Lease

        var hexDigest: String { TextSHA256.hex(Array(digest)) }
    }

    static func verifyLocalCopies(
        _ sources: [FullBackupPlan.Source], authorization: VaultAuthorization? = nil
    ) async throws -> [UUID: LocalFileCheck] {
        guard !sources.isEmpty else { return [:] }
        let (checks, includesVaultCopy) = try await ImportContentValidator.offWriter {
            var checks: [UUID: LocalFileCheck] = [:]
            var includesVaultCopy = false
            for source in sources {
                try Task.checkCancellation()
                let book = source.book
                let vaultAuthorization = book.isSecretVault ? authorization : nil
                if book.isSecretVault, vaultAuthorization == nil { continue }
                try vaultAuthorization?.check()
                guard let lease = try? BookFileAccess.open(book, bookmarkData: source.bookmarkData, allowDownload: false).lease
                else { continue }
                let hashed: (FileIdentity, Data)? = try? CoordinatedFileRead.read(lease.url) { url, _ -> (FileIdentity, Data)? in
                    try Task.checkCancellation()
                    guard let before = try FileIdentity(of: lease.url), before.size == book.fileSizeBytes,
                          let digest = try FileDigest.sha256(at: url, byteCount: before.size),
                          try FileIdentity(of: lease.url) == before else { return nil }
                    return (before, digest)
                }
                try Task.checkCancellation()
                try vaultAuthorization?.check()
                guard let hashed else { continue }
                checks[book.id] = LocalFileCheck(
                    identity: hashed.0, digest: hashed.1, bookmarkData: source.bookmarkData, lease: lease
                )
                if book.isSecretVault { includesVaultCopy = true }
            }
            return (checks, includesVaultCopy)
        }
        guard includesVaultCopy, let authorization else { return checks }
        var authorizedChecks: [UUID: LocalFileCheck] = [:]
        try authorization.withAuthorization { authorizedChecks = checks }
        return authorizedChecks
    }

    private static func memberPath(for id: UUID, extension suffix: String) -> String {
        "books/\(id.uuidString).\(suffix)"
    }

    private static func digestBytes(_ digest: String?) -> Data? {
        guard let digest, digest.utf8.count == 64 else { return nil }
        var result = Data()
        var nibble: UInt8?
        for byte in digest.utf8 {
            let value: UInt8
            switch byte {
            case 48...57: value = byte - 48
            case 65...70: value = byte - 55
            case 97...102: value = byte - 87
            default: return nil
            }
            if let high = nibble {
                result.append(high << 4 | value)
                nibble = nil
            } else {
                nibble = value
            }
        }
        return result
    }
}
