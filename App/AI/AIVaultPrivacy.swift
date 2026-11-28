import Darwin
import Foundation
import ReaderAIKit

/// Validate app-owned cache paths without accepting symlinks, including dangling ones.
enum CacheDiskPath {
    enum Kind {
        case directory, regularFile
    }

    static func exists(_ url: URL, as kind: Kind) throws -> Bool {
        try checkedPath(url, as: kind) != nil
    }

    private static func checkedPath(_ url: URL, as kind: Kind) throws -> String? {
        guard url.isFileURL else { throw POSIXError(.EINVAL) }
        let path = url.path
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        // The system may spell the sandbox home with an ancestor alias such as /var.
        // Only canonicalize that trusted prefix, not the app-owned path below it.
        let resolvedHome = home.resolvingSymlinksInPath().path
        let checkedPath: Substring
        var current: String
        if path.hasPrefix(home.path + "/") {
            checkedPath = path.dropFirst(home.path.count)
            current = resolvedHome
        } else if path.hasPrefix(resolvedHome + "/") {
            checkedPath = path.dropFirst(resolvedHome.count)
            current = resolvedHome
        } else {
            checkedPath = path[...]
            current = ""
        }
        let components = checkedPath.split(separator: "/")
        guard !components.isEmpty else { throw POSIXError(.EINVAL) }
        for (index, component) in components.enumerated() {
            guard component != ".", component != ".." else { throw POSIXError(.EINVAL) }
            current += "/" + component
            var info = stat()
            if Darwin.lstat(current, &info) != 0 {
                let code = POSIXErrorCode(rawValue: errno) ?? .EIO
                if code == .ENOENT { return nil }
                throw POSIXError(code)
            }
            let type = info.st_mode & mode_t(S_IFMT)
            if type == mode_t(S_IFLNK) { throw POSIXError(.ELOOP) }
            let expected = index == components.count - 1 ? kind : .directory
            switch expected {
            case .directory:
                guard type == mode_t(S_IFDIR) else { throw POSIXError(.ENOTDIR) }
            case .regularFile:
                guard type == mode_t(S_IFREG) else { throw POSIXError(.EINVAL) }
            }
        }
        return current
    }

    static func createDirectory(_ url: URL) throws {
        if try exists(url, as: .directory) { return }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        guard try exists(url, as: .directory) else { throw POSIXError(.ENOENT) }
    }

    static func removeIfPresent(_ url: URL, as kind: Kind) throws {
        guard let path = try checkedPath(url, as: kind) else { return }
        let item = URL(fileURLWithPath: path, isDirectory: url.hasDirectoryPath)
        guard item.resolvingSymlinksInPath().path == path else { throw POSIXError(.ELOOP) }
        do {
            try FileManager.default.removeItem(at: item)
        } catch let error as NSError where LibraryPaths.isMissing(error) {
            // Another cleanup already removed the entry.
        }
    }
}

/// Books whose AI results must not reach disk whatever a caller's (possibly stale) flag says:
/// books moving into, or moved into, the secret vault this session.
///
/// Every AI disk write goes through `write(_:to:book:)`, which checks and writes while holding
/// the lock `block` takes. Once `block` returns, writes already in flight have finished and no
/// later one can land, so a purge that follows cannot miss a file.
enum AIPersistenceGuard {
    /// An `NSLock` rather than an unfair lock: it is held across a file write.
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var blocked = Set<UUID>()
    }

    private static let state = State()

    static func allowsDisk(for bookID: UUID) -> Bool {
        state.lock.lock()
        defer { state.lock.unlock() }
        return !state.blocked.contains(bookID)
    }

    /// Writes `data` only while the book may use disk; false when blocked or the write failed.
    @discardableResult
    static func write(_ data: Data, to url: URL, book: UUID) -> Bool {
        state.lock.lock()
        defer { state.lock.unlock() }
        guard !state.blocked.contains(book) else { return false }
        do {
            _ = try CacheDiskPath.exists(url, as: .regularFile)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    static func block(_ ids: Set<UUID>) -> Set<UUID> {
        state.lock.lock()
        defer { state.lock.unlock() }
        let newlyBlocked = ids.subtracting(state.blocked)
        state.blocked.formUnion(ids)
        return newlyBlocked
    }

    static func unblock(_ ids: Set<UUID>) {
        state.lock.lock()
        defer { state.lock.unlock() }
        state.blocked.subtract(ids)
    }

    /// Cache files of a book share a hashed prefix, so they can be removed together without the
    /// file names revealing the book.
    static func fileName(_ name: String, book: UUID) -> String {
        prefix(for: book) + "-" + name
    }

    /// Removes the books' prefixed files and every unprefixed file an earlier layout wrote (those
    /// cannot be attributed to a book). Throws when a file stays behind.
    static func removeFiles(in directory: URL, bookIDs: Set<UUID>) throws {
        let prefixes = Set(bookIDs.map { prefix(for: $0) + "-" })
        try removeFiles(in: directory) { name in
            isLegacyCacheFile(name) || prefixes.contains(where: { name.hasPrefix($0) })
        }
    }

    /// The one-time cleanup of files written before cache names carried a book prefix.
    static func removeLegacyFiles(in directory: URL) throws {
        try removeFiles(in: directory, where: isLegacyCacheFile)
    }

    /// Deletes a file; one that is already gone counts as removed.
    static func removeIfPresent(_ url: URL) throws {
        try CacheDiskPath.removeIfPresent(url, as: url.hasDirectoryPath ? .directory : .regularFile)
    }

    private static func removeFiles(in directory: URL, where matches: (String) -> Bool) throws {
        guard try CacheDiskPath.exists(directory, as: .directory) else { return }
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch let error as NSError where LibraryPaths.isMissing(error) {
            return
        }
        for file in files where matches(file.lastPathComponent) {
            try CacheDiskPath.removeIfPresent(file, as: .regularFile)
        }
    }

    private static func prefix(for book: UUID) -> String {
        String(AIHash.key(["ai.book.v1", book.uuidString]).prefix(24))
    }

    private static func isLegacyCacheFile(_ name: String) -> Bool {
        guard name.hasSuffix(".json") || name.hasSuffix(".jpg") else { return false }
        let hash = name.prefix { $0 != "." }.utf8
        return hash.count == 64 && hash.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

/// Moving books into the vault could not remove their AI files, so they were not moved.
struct AIVaultPurgeError: LocalizedError {
    let underlying: Error

    var errorDescription: String? {
        String(localized: "AI 캐시와 용어집 파일을 지우지 못해 비밀 서재로 옮기지 않았어요. 저장 공간을 확인한 뒤 다시 시도해 주세요.")
    }
}

/// What the library does with AI data when books move in or out of the secret vault.
@MainActor
enum AIVaultTransition {
    /// Library glossaries taken off disk for a move, restored for books that did not move.
    struct Entry {
        fileprivate let glossaries: [UUID: TranslationGlossary]
        fileprivate let newlyBlocked: Set<UUID>
    }

    /// Before the vault flag is committed: blocks AI writes (waiting out any write in flight),
    /// then deletes the books' panel, super-resolution, translation and glossary files and their
    /// library-side memory. Throws `AIVaultPurgeError` when a file stays behind; the move must
    /// not happen then. Caches already deleted do not need to be restored.
    static func prepareVaultEntry(_ ids: Set<UUID>) async throws -> Entry {
        let newlyBlocked = AIPersistenceGuard.block(ids)
        let entry = Entry(glossaries: BookGlossaryStore.publicGlossaries(bookIDs: newlyBlocked), newlyBlocked: newlyBlocked)
        do {
            try await BookTranslationCache.shared.removePublic(bookIDs: ids)
            try await ComicPanelDetector.shared.removeFiles(bookIDs: ids)
            try await ComicSRDiskCache.shared.removeFiles(bookIDs: ids)
            try BookGlossaryStore.removePublic(bookIDs: ids)
        } catch {
            cancelVaultEntry(entry, for: ids)
            throw AIVaultPurgeError(underlying: error)
        }
        ComicSuperResolutionService.shared.clearMemory()
        return entry
    }

    /// The move did not happen for these books: writes resume and their glossaries come back.
    static func cancelVaultEntry(_ entry: Entry, for ids: Set<UUID>) {
        let toRestore = ids.intersection(entry.newlyBlocked)
        AIPersistenceGuard.unblock(toRestore)
        for id in toRestore {
            if let glossary = entry.glossaries[id] { BookGlossaryStore.save(glossary, bookID: id, persistent: true) }
        }
    }

    /// The books are in the vault (their files went before the commit): memory filled while the
    /// move ran is dropped. Writes stay blocked until they leave.
    static func didEnterVault(_ ids: Set<UUID>) async {
        guard !ids.isEmpty else { return }
        await ComicPanelDetector.shared.removeAll()
        ComicSuperResolutionService.shared.clearMemory()
    }

    /// The books left the vault: results made inside it are dropped from memory, never
    /// written, and library caching starts over.
    static func didLeaveVault(_ ids: Set<UUID>) async {
        guard !ids.isEmpty else { return }
        BookTranslationService.clearPrivateSessions(bookIDs: ids)
        BookGlossaryStore.removePrivate(bookIDs: ids)
        BookTranslationCache.removePrivate(bookIDs: ids)
        await ComicPanelDetector.shared.removeAll()
        ComicSuperResolutionService.shared.clearMemory()
        AIPersistenceGuard.unblock(ids)
    }

    /// Invalidate pending private translations before dropping their cached plaintext.
    static func didLockVault() {
        BookTranslationService.useVaultAuthorization(nil)
        BookTranslationService.clearPrivateSessions()
        BookTranslationCache.removeAllPrivate()
        BookGlossaryStore.removeAllPrivate()
        ComicSuperResolutionService.shared.clearMemory()
        Task { await ComicPanelDetector.shared.removeAll() }
    }

    /// Deleted books no longer need AI caches, glossaries, or vault write blocks (best-effort).
    static func didDeleteBooks(_ ids: Set<UUID>) async {
        guard !ids.isEmpty else { return }
        BookTranslationService.clearPrivateSessions(bookIDs: ids)
        BookTranslationCache.removePrivate(bookIDs: ids)
        BookGlossaryStore.removePrivate(bookIDs: ids)
        for id in ids {
            try? await BookTranslationCache.shared.removePublic(bookIDs: [id])
            try? BookGlossaryStore.removePublic(bookIDs: [id])
        }
        try? await ComicPanelDetector.shared.removeFiles(bookIDs: ids)
        try? await ComicSRDiskCache.shared.removeFiles(bookIDs: ids)
        ComicSuperResolutionService.shared.clearMemory()
        AIPersistenceGuard.unblock(ids)
    }
}
