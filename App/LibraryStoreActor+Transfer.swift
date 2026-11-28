import Darwin
import Foundation
import ReaderCore
import SwiftData
import TransferKit

extension LibraryStoreActor {
    func wifiTransferBooks() throws -> [Book] {
        let query = FetchDescriptor<BookRecord>(
            predicate: #Predicate { !$0.isSecretVault },
            sortBy: [SortDescriptor(\.title), SortDescriptor(\.addedAt)]
        )
        return try modelContext.fetch(query).map(\.snapshot)
    }

    /// Check the current vault flag and open the file under the same actor isolation as vault moves.
    func openWiFiTransferBook(_ id: UUID) throws -> (book: Book, download: TransferBookDownload)? {
        let query = FetchDescriptor<BookRecord>(predicate: #Predicate { $0.bookID == id && !$0.isSecretVault })
        guard let book = try modelContext.fetch(query).first?.snapshot, !book.isSecretVault else { return nil }
        let bookmark = book.storageMode == .linked ? try linkedBookmarkData(for: id) : nil
        guard let access = try? BookFileAccess.open(book, bookmarkData: bookmark, allowDownload: false) else { return nil }
        let url = access.lease.url
        let descriptor = withExtendedLifetime(access.lease) {
            url.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path else { return -1 }
                return Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            }
        }
        guard descriptor >= 0 else { return nil }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            _ = Darwin.close(descriptor)
            return nil
        }
        let suffix = url.pathExtension
        let title = book.title.isEmpty ? "book" : book.title
        let filename = suffix.isEmpty || title.lowercased().hasSuffix("." + suffix.lowercased())
            ? title : "\(title).\(suffix)"
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        return (book, TransferBookDownload(book: book.wifiTransferEntry, filename: filename, file: file,
                                           retaining: access.lease))
    }
}

extension Book {
    var wifiTransferEntry: TransferLibraryBook {
        TransferLibraryBook(id: id, title: title, byteCount: fileSizeBytes, isSecretVault: isSecretVault)
    }
}
