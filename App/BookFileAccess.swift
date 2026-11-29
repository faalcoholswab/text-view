import Darwin
import Foundation
import ReaderCore

enum BookFileAccessError: LocalizedError {
    case originalUnavailable, bookmarkUnavailable, originalChanged, notLinked

    var errorDescription: String? {
        switch self {
        case .originalUnavailable: return String(localized: "원본을 찾을 수 없어요 — 다시 연결")
        case .bookmarkUnavailable: return String(localized: "이 위치의 파일을 원본으로 연결할 수 없어요. 다른 위치에서 선택하거나 서재에 복사해 주세요.")
        case .originalChanged: return String(localized: "등록한 원본과 내용이 달라요. 같은 파일을 선택하거나 새 책으로 가져와 주세요.")
        case .notLinked: return String(localized: "원본이 연결된 책이 아니에요.")
        }
    }
}

enum BookFileAccess {
    private enum LinkedReadPolicy: Sendable {
        case coordinated(allowDownload: Bool)
        case localSearch
    }

    /// Keep this alive until the reader (including its lazy loaders) has finished with the URL.
    final class Lease: Sendable {
        let url: URL
        private let scoped: Bool

        fileprivate init(url: URL, scoped: Bool) {
            self.url = url
            self.scoped = scoped
        }

        deinit {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
    }

    /// Local-file operations (recovery, replacement, deletion) must never resolve a linked original.
    static func managedURL(for book: Book) throws -> URL {
        guard book.storageMode == .copied else { throw FileImportError.invalidFile }
        let name = (book.relativePath as NSString).lastPathComponent
        let extensionName = (name as NSString).pathExtension
        let prefix = book.isSecretVault ? "Library/.secret/" : "Library/"
        guard book.format.acceptsStoredExtension(extensionName),
              name == "\(book.id.uuidString).\(extensionName)", book.relativePath == prefix + name else {
            throw FileImportError.invalidFile
        }
        let directory = try book.isSecretVault
            ? LibraryPaths.secretDirectory(create: false)
            : LibraryPaths.directory(create: false)
        return directory.appendingPathComponent(name)
    }

    /// iOS bookmarks made from document-picker URLs carry their sandbox extension without
    /// the macOS-only `.withSecurityScope` option.
    static func bookmark(for url: URL) throws -> Data {
        guard url.isFileURL, !FileImportService.isTemporaryPickerCopy(url), !isManagedLibraryLocation(url) else {
            throw BookFileAccessError.originalUnavailable
        }
        return try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    static func open(
        _ book: Book, bookmarkData: Data?, allowDownload: Bool = true
    ) throws -> (lease: Lease, refreshed: Data?) {
        try open(book, bookmarkData: bookmarkData, policy: .coordinated(allowDownload: allowDownload))
    }

    private static func open(
        _ book: Book, bookmarkData: Data?, policy: LinkedReadPolicy
    ) throws -> (lease: Lease, refreshed: Data?) {
        guard book.storageMode == .linked else {
            return (Lease(url: try managedURL(for: book), scoped: false), nil)
        }
        guard let bookmarkData else { throw BookFileAccessError.originalUnavailable }
        do {
            var stale = false
            let url = try URL(
                resolvingBookmarkData: bookmarkData, options: .withoutUI, relativeTo: nil, bookmarkDataIsStale: &stale
            )
            let lease = Lease(url: url, scoped: url.startAccessingSecurityScopedResource())
            func checkReadable(_ input: URL) throws {
                guard !isManagedLibraryLocation(input), LibraryPaths.isSameLocation(input, url),
                      let size = try LibraryPaths.regularSize(input), size > 0 else {
                    throw BookFileAccessError.originalUnavailable
                }
                let reader = try FileHandle(forReadingFrom: input)
                try reader.close()
            }
            switch policy {
            case let .coordinated(allowDownload):
                if !allowDownload {
                    let values = try url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
                    if values.isUbiquitousItem == true, values.ubiquitousItemDownloadingStatus != .current {
                        throw BookFileAccessError.originalUnavailable
                    }
                }
                try CoordinatedFileRead.read(url) { input, _ in try checkReadable(input) }
            case .localSearch:
                try Task.checkCancellation()
                let values = try url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
                let status = values.ubiquitousItemDownloadingStatus
                if values.isUbiquitousItem == true, status != .current, status != .downloaded {
                    throw BookFileAccessError.originalUnavailable
                }
                // Unlike iCloud, third-party providers may only expose materialization via stat.
                var attributes = stat()
                guard Darwin.lstat(url.path, &attributes) == 0,
                      attributes.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                      attributes.st_flags & 0x4000_0000 == 0 else {
                    throw BookFileAccessError.originalUnavailable
                }
                try checkReadable(url)
                return (lease, nil)
            }
            return (lease, stale ? try? bookmark(for: url) : nil)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw BookFileAccessError.originalUnavailable
        }
    }

    static func open(_ book: Book, in store: LibraryStoreActor, allowDownload: Bool = true) async throws -> Lease {
        try await open(book, in: store, policy: .coordinated(allowDownload: allowDownload))
    }

    static func openLocalForSearch(_ book: Book, in store: LibraryStoreActor) async throws -> Lease {
        try await open(book, in: store, policy: .localSearch)
    }

    private static func open(_ book: Book, in store: LibraryStoreActor, policy: LinkedReadPolicy) async throws -> Lease {
        let data = book.storageMode == .linked ? try await store.linkedBookmarkData(for: book.id) : nil
        let access = try await ImportContentValidator.offWriter {
            try open(book, bookmarkData: data, policy: policy)
        }
        if let data, let refreshed = access.refreshed {
            // Compare-and-swap: a successful re-link while opening wins over the stale bookmark.
            try? await store.refreshLinkedBookmark(for: book.id, replacing: data, with: refreshed)
        }
        return access.lease
    }

    /// Do not create a second, linked identity for an app-managed copy. A bookmark can follow
    /// a renamed file, including a copy later moved into the vault.
    private static func isManagedLibraryLocation(_ url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        let roots = [try? LibraryPaths.directory(create: false), try? LibraryPaths.secretDirectory(create: false)]
        return roots.compactMap { $0 }.contains { path == $0.path || path.hasPrefix($0.path + "/") }
    }
}
