import Darwin
import Foundation
import ReaderCore

enum BookFileAccessError: LocalizedError {
    case originalUnavailable, bookmarkUnavailable, originalChanged, notLinked

    var errorDescription: String? {
        switch self {
        case .originalUnavailable: return String(localized: "원본을 찾을 수 없어요 — 다시 연결")
        case .bookmarkUnavailable: return String(localized: "이 위치에서는 원본을 다시 열 수 있는 링크를 만들 수 없어요. 다른 위치의 원본을 선택하거나 복사할 파일을 다시 선택해 주세요.")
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

    // Lazy readers must retain the lease through their last URL access.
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

    static func checkLinkTarget(_ url: URL) throws {
        guard url.isFileURL, !FileImportService.isTemporaryPickerCopy(url), !isManagedLibraryLocation(url) else {
            throw BookFileAccessError.bookmarkUnavailable
        }
    }

    private static func resolve(_ data: Data, stale: inout Bool) throws -> Lease {
        let url = try URL(resolvingBookmarkData: data, options: .withoutUI, relativeTo: nil, bookmarkDataIsStale: &stale)
        let lease = Lease(url: url, scoped: url.startAccessingSecurityScopedResource())
        try checkLinkTarget(url)
        return lease
    }

    private static func checkReadable(_ input: URL, at url: URL) throws {
        try checkLinkTarget(input)
        guard LibraryPaths.isSameLocation(input, url), let size = try LibraryPaths.regularSize(input), size > 0 else {
            throw BookFileAccessError.originalUnavailable
        }
        let reader = try FileHandle(forReadingFrom: input)
        try reader.close()
    }

    // iOS picker bookmarks carry sandbox access without macOS's `.withSecurityScope`.
    static func bookmark(for url: URL, matching identity: FileIdentity? = nil) throws -> Data {
        try checkLinkTarget(url)
        for options: URL.BookmarkCreationOptions in [.minimalBookmark, []] {
            try Task.checkCancellation()
            do {
                let data = try url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
                var stale = false
                let lease = try resolve(data, stale: &stale)
                defer { withExtendedLifetime(lease) {} }
                guard !stale, LibraryPaths.isSameLocation(lease.url, url) else { continue }
                try CoordinatedFileRead.read(lease.url) { input, _ in
                    try checkReadable(input, at: lease.url)
                    if let identity, try FileIdentity(of: input) != identity {
                        throw BookFileAccessError.originalChanged
                    }
                }
                return data
            } catch BookFileAccessError.originalChanged {
                throw BookFileAccessError.originalChanged
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }
        }
        throw BookFileAccessError.bookmarkUnavailable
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
            let lease = try resolve(bookmarkData, stale: &stale)
            let url = lease.url
            switch policy {
            case let .coordinated(allowDownload):
                if !allowDownload {
                    let values = try url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
                    if values.isUbiquitousItem == true, values.ubiquitousItemDownloadingStatus != .current {
                        throw BookFileAccessError.originalUnavailable
                    }
                }
                try CoordinatedFileRead.read(url) { input, _ in try checkReadable(input, at: url) }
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
                try checkReadable(url, at: url)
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
            try? await store.refreshLinkedBookmark(for: book.id, replacing: data, with: refreshed)
        }
        return access.lease
    }

    // A bookmark can follow an app-managed copy into the vault.
    private static func isManagedLibraryLocation(_ url: URL) -> Bool {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        let roots = [try? LibraryPaths.directory(create: false), try? LibraryPaths.secretDirectory(create: false)]
        return roots.compactMap { $0 }.contains { path == $0.path || path.hasPrefix($0.path + "/") }
    }
}
