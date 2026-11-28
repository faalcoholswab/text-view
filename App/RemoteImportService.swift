import Foundation
import os
import ReaderCore
import RemoteKit

enum RemoteImportService {
    static let maxDownloadBytes: UInt64 = 2 * 1024 * 1024 * 1024
    private static let activeImports = OSAllocatedUnfairLock(initialState: 0)

    private static var downloadRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("RemoteDownload", isDirectory: true)
    }

    static func canImport(_ item: RemoteItem) -> Bool {
        !item.isDirectory && item.fileExtension.map(BookFormat.importableExtensions.contains) == true
    }

    static func importItem(
        _ item: RemoteItem, from server: RemoteServer, using library: any RemoteLibrary,
        into store: LibraryStoreActor, progress: @escaping RemoteDownloadProgressHandler
    ) async throws -> Book {
        try Task.checkCancellation()
        guard item.id.serverID == server.id else { throw RemoteLibraryError.serverMismatch }
        guard !item.isDirectory else { throw RemoteLibraryError.itemIsDirectory(item.name) }
        guard canImport(item), let ext = item.fileExtension else { throw FileImportError.unsupported }
        let folder = downloadRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        activeImports.withLock { $0 += 1 }
        defer {
            try? FileManager.default.removeItem(at: folder)
            activeImports.withLock { $0 -= 1 }
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw RemoteLibraryError.invalidTemporaryFileURL
        }

        let temporary = folder.appendingPathComponent(safeName(item.name, extension: ext), isDirectory: false)
        do {
            try await library.download(item.id, from: server, to: temporary, maxBytes: maxDownloadBytes, progress: progress)
            try Task.checkCancellation()
            let book = try await FileImportService.importFile(temporary, origin: .picker, replacing: nil, into: store)
            await RemoteProgressSyncService.shared.didImport(book, item: item.id, server: server, library: library, store: store)
            return book
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }

    static func removeLeftovers() {
        activeImports.withLock { count in
            guard count == 0 else { return }
            try? FileManager.default.removeItem(at: downloadRoot)
        }
    }

    private static func safeName(_ name: String, extension ext: String) -> String {
        let invalid = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:\\"))
        let cleaned = name.components(separatedBy: invalid).joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let expectedSuffix = ".\(ext)"
        let hasExtension = cleaned.suffix(expectedSuffix.count).lowercased() == expectedSuffix
        let suffix = hasExtension ? String(cleaned.suffix(expectedSuffix.count)) : expectedSuffix
        let stem = hasExtension ? String(cleaned.dropLast(expectedSuffix.count)) : cleaned
        var prefix = ""
        var remaining = 200 - suffix.utf8.count
        for character in stem {
            let count = character.utf8.count
            guard count <= remaining else { break }
            prefix.append(character)
            remaining -= count
        }
        if prefix.isEmpty || prefix == "." || prefix == ".." { prefix = "원격 문서" }
        return prefix + suffix
    }
}
