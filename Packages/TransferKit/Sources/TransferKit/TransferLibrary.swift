import Foundation

public struct TransferLibraryBook: Sendable, Encodable {
    public let id: UUID
    public let title: String
    public let byteCount: UInt64
    public let isSecretVault: Bool

    public init(id: UUID, title: String, byteCount: UInt64, isSecretVault: Bool) {
        self.id = id
        self.title = title
        self.byteCount = byteCount
        self.isSecretVault = isSecretVault
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, byteCount
    }
}

public struct TransferBookDownload: Sendable {
    public let book: TransferLibraryBook
    public let filename: String
    let file: FileHandle
    private let accessLease: (any Sendable)?

    /// Pass a newly opened regular file. Ownership of the handle transfers to the router.
    public init(book: TransferLibraryBook, filename: String, file: FileHandle, retaining accessLease: (any Sendable)? = nil) {
        self.book = book
        self.filename = filename
        self.file = file
        self.accessLease = accessLease
    }

    func close() {
        withExtendedLifetime(accessLease) { try? file.close() }
    }
}

public struct TransferLibraryProvider: Sendable {
    let listBooks: @Sendable () async throws -> [TransferLibraryBook]
    let openBook: @Sendable (UUID) async throws -> TransferBookDownload?
    let backupMetadata: @Sendable () async throws -> Data

    /// Resolve only public books in `openBook`. The router also checks the returned ID and vault flag.
    /// `backupMetadata` must export only public-library metadata (the router does not interpret it).
    public init(
        listBooks: @escaping @Sendable () async throws -> [TransferLibraryBook],
        openBook: @escaping @Sendable (UUID) async throws -> TransferBookDownload?,
        backupMetadata: @escaping @Sendable () async throws -> Data
    ) {
        self.listBooks = listBooks
        self.openBook = openBook
        self.backupMetadata = backupMetadata
    }
}

enum TransferAttachment {
    static func contentDisposition(filename: String) -> String {
        let safeName = safeFilename(filename)
        let fallback = safeName.utf8.map { byte -> UInt8 in
            asciiAlphanumeric(byte) || [0x20, 0x2D, 0x2E, 0x5F].contains(byte) ? byte : 0x5F
        }
        let encoded = safeName.utf8.map { byte -> String in
            if asciiAlphanumeric(byte) || "!#$&+-.^_`|~".utf8.contains(byte) {
                return String(Unicode.Scalar(byte))
            }
            return String(format: "%%%02X", Int(byte))
        }.joined()
        return "attachment; filename=\"\(String(decoding: fallback, as: UTF8.self))\"; filename*=UTF-8''\(encoded)"
    }

    private static func safeFilename(_ filename: String) -> String {
        let trim = CharacterSet(charactersIn: ". ")
        let filename = filename.trimmingCharacters(in: trim)
        let maxBytes = 180
        var stem = filename
        var suffix = ""
        let scalars = filename.unicodeScalars
        // A prepend scalar can make the delimiter part of a larger Character.
        if let dot = scalars.lastIndex(of: ".") {
            let ext = String(scalars[scalars.index(after: dot)...])
            if !ext.isEmpty, ext.utf8.count <= maxBytes - "download.".utf8.count,
               ext.utf8.allSatisfy(asciiAlphanumeric) {
                suffix = "." + ext
                stem = String(scalars[..<dot])
            }
        }
        var remaining = maxBytes - suffix.utf8.count
        var safeStem = ""
        for grapheme in stem {
            let sanitized = String(String.UnicodeScalarView(grapheme.unicodeScalars.map { scalar in
                if CharacterSet.controlCharacters.contains(scalar) || scalar == "/" || scalar == "\\" {
                    return "_" as Unicode.Scalar
                }
                return scalar
            }))
            let count = sanitized.utf8.count
            guard count <= remaining else { break }
            safeStem += sanitized
            remaining -= count
        }
        safeStem = safeStem.trimmingCharacters(in: trim)
        return (safeStem.isEmpty ? "download" : safeStem) + suffix
    }

    private static func asciiAlphanumeric(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
    }
}
