import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum TextUTF8ConversionError: Error, Equatable, Sendable {
    case alreadyUTF8
    /// A previous conversion's original is still kept; restore it before converting again.
    case backupExists
    case noBackup
    /// The backup, its offset map or its record no longer match each other.
    case backupDamaged
    /// The file changed while it was being converted or restored.
    case sourceChanged
    case writeFailed(Int32)
}

/// Monotonic checkpoints pairing a source byte offset with the UTF-8 byte offset of the same
/// scalar boundary in the converted file. A checkpoint is added at the first scalar boundary
/// at or after `spacing` source bytes. `TextOffsetRemapper` refines positions from the source bytes.
public struct TextOffsetMap: Sendable, Equatable {
    public static let spacing: UInt64 = 1024
    // A four-byte scalar may start one byte before the spacing threshold.
    fileprivate static let maximumCheckpointSpan = spacing + 3
    public let sourceByteCount: UInt64
    public let utf8ByteCount: UInt64
    public private(set) var sourceOffsets: [UInt64]
    public private(set) var utf8Offsets: [UInt64]

    init(sourceByteCount: UInt64, utf8ByteCount: UInt64, sourceOffsets: [UInt64], utf8Offsets: [UInt64]) {
        self.sourceByteCount = sourceByteCount
        self.utf8ByteCount = utf8ByteCount
        self.sourceOffsets = sourceOffsets
        self.utf8Offsets = utf8Offsets
    }

    public var checkpointCount: Int { sourceOffsets.count }

    /// The last checkpoint at or before `offset` in source (`inSource`) or UTF-8 coordinates.
    func checkpoint(atOrBefore offset: UInt64, inSource: Bool) -> Int {
        let values = inSource ? sourceOffsets : utf8Offsets
        var low = 0
        var high = values.count
        while low < high {
            let mid = low + (high - low) / 2
            if values[mid] <= offset { low = mid + 1 } else { high = mid }
        }
        return max(0, low - 1)
    }

    private static let magic: [UInt8] = Array("TOM1".utf8)

    /// Delta varints plus a trailing SHA-256 of everything before it.
    public func encoded() -> Data {
        var bytes = Self.magic
        func varint(_ value: UInt64) {
            var value = value
            while value >= 0x80 {
                bytes.append(UInt8(value & 0x7F) | 0x80)
                value >>= 7
            }
            bytes.append(UInt8(value))
        }
        varint(sourceByteCount)
        varint(utf8ByteCount)
        varint(UInt64(sourceOffsets.count))
        var previous = (UInt64(0), UInt64(0))
        for (source, utf8) in zip(sourceOffsets, utf8Offsets) {
            varint(source - previous.0)
            varint(utf8 - previous.1)
            previous = (source, utf8)
        }
        bytes += TextSHA256.digest(of: bytes)
        return Data(bytes)
    }

    public init?(decoding data: Data) {
        let bytes = [UInt8](data)
        guard bytes.count >= Self.magic.count + 32, Array(bytes.prefix(4)) == Self.magic else { return nil }
        let body = bytes.count - 32
        guard TextSHA256.digest(of: bytes[..<body]) == Array(bytes[body...]) else { return nil }
        var cursor = Self.magic.count
        func varint() -> UInt64? {
            var value: UInt64 = 0
            var shift: UInt64 = 0
            while cursor < body, shift < 64 {
                let byte = bytes[cursor]
                cursor += 1
                value |= UInt64(byte & 0x7F) << shift
                if byte < 0x80 { return value }
                shift += 7
            }
            return nil
        }
        guard let sourceCount = varint(), let utf8Count = varint(), let count = varint(),
              count >= 1, count <= UInt64(body) else { return nil }
        var sources: [UInt64] = []
        var utf8s: [UInt64] = []
        var previous = (UInt64(0), UInt64(0))
        for _ in 0..<count {
            guard let ds = varint(), ds <= Self.maximumCheckpointSpan, let du = varint() else { return nil }
            let (source, overflowS) = previous.0.addingReportingOverflow(ds)
            let (utf8, overflowU) = previous.1.addingReportingOverflow(du)
            guard !overflowS, !overflowU, source <= sourceCount, utf8 <= utf8Count else { return nil }
            if !sources.isEmpty { guard source > previous.0, utf8 >= previous.1 else { return nil } }
            sources.append(source)
            utf8s.append(utf8)
            previous = (source, utf8)
        }
        guard cursor == body, sources.last == sourceCount, utf8s.last == utf8Count,
              utf8s.first == 0 || utf8s.first == 3 else { return nil }
        self.init(sourceByteCount: sourceCount, utf8ByteCount: utf8Count, sourceOffsets: sources, utf8Offsets: utf8s)
    }
}

/// Exact position remapping between a legacy-encoded file and its UTF-8 conversion: the map's
/// nearest checkpoint, then a walk over at most one checkpoint span of the source file.
/// Offsets inside a scalar snap to its start.
public struct TextOffsetRemapper: Sendable {
    public let map: TextOffsetMap
    /// The original (legacy-encoded) file, such as the backup.
    public let sourceFileURL: URL
    public let encoding: TextEncodingKind

    public init(map: TextOffsetMap, sourceFileURL: URL, encoding: TextEncodingKind) {
        self.map = map
        self.sourceFileURL = sourceFileURL
        self.encoding = encoding
    }

    public func utf8Offset(forSourceOffset offset: UInt64) throws -> UInt64 {
        try utf8Offsets(forSourceOffsets: [offset])[0]
    }

    public func sourceOffset(forUTF8Offset offset: UInt64) throws -> UInt64 {
        try sourceOffsets(forUTF8Offsets: [offset])[0]
    }

    public func utf8Offsets(forSourceOffsets offsets: [UInt64]) throws -> [UInt64] {
        try remap(offsets, fromSource: true)
    }

    public func sourceOffsets(forUTF8Offsets offsets: [UInt64]) throws -> [UInt64] {
        try remap(offsets, fromSource: false)
    }

    private func remap(_ offsets: [UInt64], fromSource: Bool) throws -> [UInt64] {
        guard !offsets.isEmpty else { return [] }
        let handle = try FileHandle(forReadingFrom: sourceFileURL)
        defer { try? handle.close() }
        return try offsets.map { offset in
            let limit = fromSource ? map.sourceByteCount : map.utf8ByteCount
            if offset >= limit { return fromSource ? map.utf8ByteCount : map.sourceByteCount }
            let first = fromSource ? map.sourceOffsets[0] : map.utf8Offsets[0]
            // Offsets in either file's signature map to the first content byte.
            if offset <= first { return fromSource ? map.utf8Offsets[0] : map.sourceOffsets[0] }
            let k = map.checkpoint(atOrBefore: offset, inSource: fromSource)
            var source = map.sourceOffsets[k]
            var utf8 = map.utf8Offsets[k]
            if (fromSource ? source : utf8) == offset { return fromSource ? utf8 : source }
            let spanEnd = k + 1 < map.sourceOffsets.count ? map.sourceOffsets[k + 1] : map.sourceByteCount
            let (span, underflow) = spanEnd.subtractingReportingOverflow(source)
            guard !underflow, span <= TextOffsetMap.maximumCheckpointSpan, let count = Int(exactly: span) else {
                throw TextUTF8ConversionError.backupDamaged
            }
            try handle.seek(toOffset: source)
            guard let data = try handle.read(upToCount: count), data.count == count else {
                throw TextUTF8ConversionError.backupDamaged
            }
            let bytes = [UInt8](data)
            let text = try TextDecoder.decode(bytes[...], as: encoding)
            var index = 0
            for scalar in text.unicodeScalars {
                guard index < bytes.count else { break }
                let sourceWidth = UInt64(TextBoundaries.width(encoding, in: bytes, at: index))
                let utf8Width = UInt64(UTF8.width(scalar))
                if fromSource ? source + sourceWidth > offset : utf8 + utf8Width > offset { break }
                source += sourceWidth
                utf8 += utf8Width
                index += Int(sourceWidth)
            }
            return fromSource ? utf8 : source
        }
    }
}

/// What a conversion wrote; stored next to the backup as JSON.
public struct TextUTF8BackupInfo: Codable, Sendable, Equatable {
    public let bookID: String
    public let sourceEncodingID: String
    public let sourceByteCount: UInt64
    public let sourceSHA256: String
    public let utf8ByteCount: UInt64
    public let utf8SHA256: String
    /// The book's encoding choice before the conversion, restored with the original.
    public let originalPreferredEncodingID: String?
    /// Units that did not decode and became U+FFFD in the UTF-8 file.
    public let replacementCount: Int
    public let createdAt: Date
    var offsetMapSHA256: String? = nil
}

/// A pending record update for a replaced file. Written before the replace and removed only after
/// the record is saved (and, for a restore, after the backup is gone), so a crash in between is
/// finished, abandoned or held for the reader to resolve on the next launch.
public struct TextConversionJournal: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case convert, restore }
    public enum Resolution: Equatable, Sendable {
        /// The file is verifiably the replacement but the record was not updated: update it now.
        case apply
        /// The record carries this transaction and the file is the replacement: only clean up.
        case alreadyApplied
        /// The file is verifiably the one that was to be replaced: it never was; drop the attempt.
        case abandon
        /// Neither can be established (the file is missing or holds other bytes): keep the journal
        /// and the backup, and keep the book closed until it is resolved.
        case conflict
    }

    public let kind: Kind
    public let bookID: String
    /// Identifies this replacement. The record update stores it in the same save as the encoding
    /// and remapped positions, so whether the update happened never depends on content hashes; it
    /// also names the replacement's staging file next to the library file.
    public let transactionID: UUID
    public let fromByteCount: UInt64
    public let fromSHA256: String
    public let toByteCount: UInt64
    public let toSHA256: String
    /// The encoding the record gets once the file is replaced.
    public let toEncodingID: String?
    /// The replaced file's name in the library directory, recorded so recovery can remove the
    /// transaction's staging file even after the book's row is gone. Read through
    /// `destinationURL(in:)`, which accepts only a plain name starting with the book ID.
    public let destinationFileName: String?

    public init(
        kind: Kind, bookID: String, transactionID: UUID, fromByteCount: UInt64, fromSHA256: String,
        toByteCount: UInt64, toSHA256: String, toEncodingID: String?, destinationFileName: String? = nil
    ) {
        self.kind = kind
        self.bookID = bookID
        self.transactionID = transactionID
        self.fromByteCount = fromByteCount
        self.fromSHA256 = fromSHA256
        self.toByteCount = toByteCount
        self.toSHA256 = toSHA256
        self.toEncodingID = toEncodingID
        self.destinationFileName = destinationFileName
    }

    /// This journal for replacing the file named `name` in the library directory.
    public func replacing(fileNamed name: String) -> TextConversionJournal {
        TextConversionJournal(
            kind: kind, bookID: bookID, transactionID: transactionID, fromByteCount: fromByteCount,
            fromSHA256: fromSHA256, toByteCount: toByteCount, toSHA256: toSHA256, toEncodingID: toEncodingID,
            destinationFileName: name
        )
    }

    /// The replaced file in `directory`; nil unless the recorded name is a plain file name (no
    /// separator, not hidden) of the form `<bookID>.<extension>`, so a damaged journal can never
    /// point recovery at another file.
    public func destinationURL(in directory: URL) -> URL? {
        guard let name = destinationFileName, !name.contains("/"), !name.contains("\0"),
              name.hasPrefix("\(bookID)."), name.count > bookID.count + 1,
              !name.dropFirst(bookID.count + 1).contains(".") else { return nil }
        return directory.appendingPathComponent(name)
    }

    /// The transaction's staging file next to the recorded destination.
    public func stagingURL(in directory: URL) -> URL? {
        destinationURL(in: directory).map { TextUTF8Converter.stagingURL(for: $0, transactionID: transactionID) }
    }

    /// - Parameters:
    ///   - fileSHA256: The library file's hash, nil when it is missing or not `toByteCount` long
    ///     and not `fromByteCount` long either.
    ///   - recordApplied: The record carries `transactionID`.
    public func resolve(fileSHA256: String?, recordApplied: Bool) -> Resolution {
        if recordApplied { return fileSHA256 == toSHA256 ? .alreadyApplied : .conflict }
        if fileSHA256 == toSHA256 { return .apply }
        if fileSHA256 == fromSHA256 { return .abandon }
        return .conflict
    }
}

/// `Backups/<bookID>.bak` with its offset map, info and pending journal. Every file here is
/// written to a temporary name and renamed into place.
public struct TextUTF8BackupStore: Sendable {
    public let directory: URL

    public init(directory: URL) { self.directory = directory }

    public func backupURL(for bookID: String) -> URL { file(bookID, "bak") }
    func mapURL(for bookID: String) -> URL { file(bookID, "map") }
    func infoURL(for bookID: String) -> URL { file(bookID, "json") }
    func journalURL(for bookID: String) -> URL { file(bookID, "journal") }
    func preparingURL(for bookID: String) -> URL { file(bookID, "preparing") }
    func partURL(for bookID: String, _ purpose: String) -> URL { file(bookID, "\(purpose).part") }

    private func file(_ bookID: String, _ suffix: String) -> URL {
        directory.appendingPathComponent("\(bookID).\(suffix)")
    }

    public enum BackupState: Equatable, Sendable {
        case absent
        case intact
        case damaged
        case inaccessible
    }

    public func backupState(bookID: String) -> BackupState {
        let urls = [backupURL(for: bookID), mapURL(for: bookID), infoURL(for: bookID)]
        var presentCount = 0
        for url in urls {
            var st = stat()
            if lstat(url.path, &st) == 0 {
                presentCount += 1
            } else if errno != ENOENT {
                return .inaccessible
            }
        }
        if presentCount == 0 { return .absent }
        guard presentCount == urls.count else { return .damaged }
        let infoData: Data
        do {
            infoData = try Data(contentsOf: infoURL(for: bookID))
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return .damaged
        } catch {
            return .inaccessible
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let info = try? decoder.decode(TextUTF8BackupInfo.self, from: infoData), info.bookID == bookID,
              let size = Self.regularSize(backupURL(for: bookID)), size == info.sourceByteCount,
              let mapSize = Self.regularSize(mapURL(for: bookID)), mapSize > 0,
              let mapData = try? Data(contentsOf: mapURL(for: bookID)),
              Self.validatedMap(mapData, for: info) != nil else {
            return .damaged
        }
        return .intact
    }

    public func hasBackup(bookID: String) -> Bool {
        backupState(bookID: bookID) == .intact
    }

    public func info(bookID: String) throws -> TextUTF8BackupInfo {
        guard let data = try? Data(contentsOf: infoURL(for: bookID)) else { throw TextUTF8ConversionError.noBackup }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let info = try? decoder.decode(TextUTF8BackupInfo.self, from: data), info.bookID == bookID else {
            throw TextUTF8ConversionError.backupDamaged
        }
        return info
    }

    public func offsetMap(bookID: String) throws -> TextOffsetMap {
        try offsetMap(for: info(bookID: bookID))
    }

    private func offsetMap(for info: TextUTF8BackupInfo) throws -> TextOffsetMap {
        guard let data = try? Data(contentsOf: mapURL(for: info.bookID)) else { throw TextUTF8ConversionError.noBackup }
        guard let map = Self.validatedMap(data, for: info) else { throw TextUTF8ConversionError.backupDamaged }
        return map
    }

    private static func validatedMap(_ data: Data, for info: TextUTF8BackupInfo) -> TextOffsetMap? {
        guard info.offsetMapSHA256.map({ $0 == TextSHA256.hexDigest(of: data) }) ?? true,
              let map = TextOffsetMap(decoding: data), map.sourceByteCount == info.sourceByteCount,
              map.utf8ByteCount == info.utf8ByteCount else { return nil }
        return map
    }

    /// Maps original-file positions to the converted file (and back, for a restore).
    public func remapper(bookID: String) throws -> TextOffsetRemapper {
        try remapper(for: info(bookID: bookID))
    }

    private func remapper(for info: TextUTF8BackupInfo) throws -> TextOffsetRemapper {
        guard let encoding = TextEncodingKind(rawValue: info.sourceEncodingID) else {
            throw TextUTF8ConversionError.backupDamaged
        }
        return TextOffsetRemapper(map: try offsetMap(for: info), sourceFileURL: backupURL(for: info.bookID), encoding: encoding)
    }

    /// `remapper(bookID:)` after checking the backup's bytes against its recorded size and hash,
    /// for replaying a replacement from the backup alone.
    public func verifiedRemapper(bookID: String) throws -> TextOffsetRemapper {
        try verifiedRemapper(for: info(bookID: bookID))
    }

    private func verifiedRemapper(for info: TextUTF8BackupInfo) throws -> TextOffsetRemapper {
        let remapper = try remapper(for: info)
        let backup = try TextUTF8Converter.digest(of: backupURL(for: info.bookID))
        guard backup.size == info.sourceByteCount, backup.sha256 == info.sourceSHA256 else {
            throw TextUTF8ConversionError.backupDamaged
        }
        return remapper
    }

    /// `verifiedRemapper(bookID:)` for replaying `journal`: the backup's info must describe exactly
    /// the journal's two files (original → UTF-8 for a conversion, the reverse for a restore), so
    /// positions are never moved through the map of another conversion.
    public func verifiedRemapper(for journal: TextConversionJournal) throws -> TextOffsetRemapper {
        let info = try info(bookID: journal.bookID)
        let original = (info.sourceByteCount, info.sourceSHA256)
        let converted = (info.utf8ByteCount, info.utf8SHA256)
        let (from, to) = journal.kind == .convert ? (original, converted) : (converted, original)
        guard from == (journal.fromByteCount, journal.fromSHA256), to == (journal.toByteCount, journal.toSHA256) else {
            throw TextUTF8ConversionError.backupDamaged
        }
        return try verifiedRemapper(for: info)
    }

    /// Removes the backup, its map and info, and any temporary parts; the journal and the
    /// preparation marker are left to their owners. Throws when one could not be removed, so the
    /// caller keeps whatever makes the cleanup retried.
    public func removeBackup(bookID: String) throws {
        for url in [backupURL(for: bookID), mapURL(for: bookID), infoURL(for: bookID),
                    partURL(for: bookID, "bak"), partURL(for: bookID, "utf8"),
                    partURL(for: bookID, "utf8.tmp"), partURL(for: bookID, "restore")] {
            try Self.remove(url)
        }
    }

    public func writeJournal(_ journal: TextConversionJournal) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(journal).write(to: journalURL(for: journal.bookID), options: .atomic)
    }

    public func removeJournal(bookID: String) throws {
        try Self.remove(journalURL(for: bookID))
    }

    /// Removes `url`; a file that is already gone is not an error.
    public static func removeFile(_ url: URL) throws { try remove(url) }

    static func remove(_ url: URL) throws {
        guard unlink(url.path) == 0 || errno == ENOENT else { throw TextUTF8ConversionError.writeFailed(errno) }
    }

    public func hasJournal(bookID: String) -> Bool {
        FileManager.default.fileExists(atPath: journalURL(for: bookID).path)
    }

    public func journal(bookID: String) -> TextConversionJournal? {
        guard let data = try? Data(contentsOf: journalURL(for: bookID)),
              let journal = try? JSONDecoder().decode(TextConversionJournal.self, from: data),
              journal.bookID == bookID else { return nil }
        return journal
    }

    /// Marks a conversion whose backup is being made. Written before the backup exists and removed
    /// once a journal takes over (or the attempt is discarded), so a backup left by a crash
    /// before any replacement is recognized as an orphan.
    public func markPreparing(bookID: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data().write(to: preparingURL(for: bookID), options: .atomic)
    }

    public func clearPreparing(bookID: String) throws {
        try Self.remove(preparingURL(for: bookID))
    }

    public func isPreparing(bookID: String) -> Bool {
        FileManager.default.fileExists(atPath: preparingURL(for: bookID).path)
    }

    /// Books whose conversion was being prepared, with or without a journal.
    public func preparingBookIDs() -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        return names.filter { $0.hasSuffix(".preparing") }.map { String($0.dropLast(".preparing".count)) }.sorted()
    }

    /// Removes the copy a restore attempt made of the backup; the backup itself stays.
    public func removeRestoreCopy(bookID: String) throws {
        try Self.remove(partURL(for: bookID, "restore"))
    }

    /// Removes the working copies of an attempt (the backup being written, the converted
    /// candidate, a restore copy) and keeps the backup, its map and info. Part of every journal's
    /// cleanup before the journal goes, so a crash after a rename never strands a copy.
    public func removePreparedCopies(bookID: String) throws {
        for purpose in ["bak", "utf8", "utf8.tmp", "restore"] { try Self.remove(partURL(for: bookID, purpose)) }
    }

    /// Books with a restore copy left over (a restore that failed before any journal took over).
    public func restoreCopyBookIDs() -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        let suffix = ".restore.part"
        return names.filter { $0.hasSuffix(suffix) }.map { String($0.dropLast(suffix.count)) }.sorted()
    }

    /// Drops an interrupted preparation: its backup files, then its marker, which stays (so the
    /// next launch retries) when a file could not be removed.
    public func discardPreparation(bookID: String) throws {
        try removeBackup(bookID: bookID)
        try clearPreparing(bookID: bookID)
    }

    /// Pending journals; an unreadable one is skipped and left for inspection.
    public func journals() -> [TextConversionJournal] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        return names.filter { $0.hasSuffix(".journal") }.sorted().compactMap { name in
            guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
                  let journal = try? JSONDecoder().decode(TextConversionJournal.self, from: data),
                  name == "\(journal.bookID).journal" else { return nil }
            return journal
        }
    }

    func writeInfo(_ info: TextUTF8BackupInfo) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try encoder.encode(info).write(to: infoURL(for: info.bookID), options: .atomic)
    }

    static func regularSize(_ url: URL) -> UInt64? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attributes[.type] as? FileAttributeType) == .typeRegular || attributes[.type] as? String == FileAttributeType.typeRegular.rawValue,
              let size = attributes[.size] as? NSNumber else { return nil }
        return size.uint64Value
    }
}

/// A converted copy and its backup, ready to replace the original.
public struct TextUTF8PreparedConversion: Sendable {
    public let info: TextUTF8BackupInfo
    public let convertedFileURL: URL
    /// Nil when `isByteIdentical`.
    public let remapper: TextOffsetRemapper?
    /// The UTF-8 bytes equal the original ones (such as ASCII read as CP949): nothing is replaced
    /// or backed up, and every position stays; only the encoding changes.
    public var isByteIdentical: Bool { remapper == nil }
}

/// A verified copy of the backup, ready to replace the converted file.
public struct TextUTF8PreparedRestore: Sendable {
    public let info: TextUTF8BackupInfo
    public let restoredFileURL: URL
    /// Maps converted-file positions back with `sourceOffsets(forUTF8Offsets:)`.
    public let remapper: TextOffsetRemapper
}

/// Streams a legacy-encoded file to UTF-8 through `FileTextChunkLoader`, so scalars split across
/// read blocks decode exactly as the reader decodes them and memory stays bounded.
public enum TextUTF8Converter {
    public static let defaultChunkSize = 256 * 1024
    private static let copyBlock = 256 * 1024

    private final class BookReservations: @unchecked Sendable {
        private let lock = NSLock()
        private var active: Set<String> = []

        private func key(directory: URL, bookID: String) -> String {
            "\(directory.resolvingSymlinksInPath().standardizedFileURL.path)\0\(bookID)"
        }

        func acquire(directory: URL, bookID: String) -> Bool {
            let k = key(directory: directory, bookID: bookID)
            lock.lock()
            defer { lock.unlock() }
            return active.insert(k).inserted
        }

        func release(directory: URL, bookID: String) {
            let k = key(directory: directory, bookID: bookID)
            lock.lock()
            active.remove(k)
            lock.unlock()
        }
    }

    private static let reservations = BookReservations()

    public struct Conversion: Sendable {
        public let sourceEncoding: TextEncodingKind
        public let sourceByteCount: UInt64
        public let sourceSHA256: String
        public let utf8ByteCount: UInt64
        public let utf8SHA256: String
        public let replacementCount: Int
        public let offsetMap: TextOffsetMap
    }

    /// Writes the UTF-8 text of `sourceURL` to `destinationURL` through a temporary file renamed
    /// into place. A signature is added only when the text starts with U+FEFF.
    public static func convert(
        sourceURL: URL, encoding: TextEncodingKind?, destinationURL: URL, chunkSize: Int = defaultChunkSize
    ) async throws -> Conversion {
        let loader = try FileTextChunkLoader(
            fileURL: sourceURL, encodingOverride: encoding, chunkSize: min(chunkSize, FileTextChunkLoader.maximumChunkSize)
        )
        let temporary = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            let result = try await write(loader, to: temporary)
            await loader.close()
            try replace(temporary, over: destinationURL)
            return result
        } catch {
            await loader.close()
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    static func write(_ loader: FileTextChunkLoader, to output: URL) async throws -> Conversion {
        let detection = await loader.detection
        guard !(detection.encoding == .utf8 && detection.bomLength == 0) else { throw TextUTF8ConversionError.alreadyUTF8 }
        let encoding = detection.encoding
        guard FileManager.default.createFile(atPath: output.path, contents: nil) else {
            throw TextUTF8ConversionError.writeFailed(errno)
        }
        let sink = try FileHandle(forWritingTo: output)
        defer { try? sink.close() }

        var sourceHash = TextSHA256()
        var utf8Hash = TextSHA256()
        let sourceBOM = try await loader.sourceBOM()
        sourceHash.update(sourceBOM)
        let contentStart = UInt64(sourceBOM.count)
        var read = try await loader.chunkWithSourceBytes(after: nil)
        var utf8Position: UInt64 = 0
        if read?.chunk.text.unicodeScalars.first?.value == 0xFEFF {
            let signature = Data([0xEF, 0xBB, 0xBF])
            try sink.write(contentsOf: signature)
            utf8Hash.update(signature)
            utf8Position = UInt64(signature.count)
        }
        var sourceOffsets: [UInt64] = [contentStart]
        var utf8Offsets: [UInt64] = [utf8Position]
        var sourcePosition = contentStart
        var replacements = 0
        while let (current, bytes) = read {
            try Task.checkCancellation()
            guard current.byteRange.lowerBound == sourcePosition else { throw TextUTF8ConversionError.sourceChanged }
            sourceHash.update(bytes)
            var text = current.text
            // Walk the decoded UTF-8 storage and the source bytes together, a scalar at a time.
            let paired = text.withUTF8 { decoded in
                bytes.withUnsafeBufferPointer { source in
                    var index = 0
                    var cursor = 0
                    while cursor < decoded.count {
                        guard index < source.count else { return false }
                        if sourcePosition - sourceOffsets[sourceOffsets.count - 1] >= TextOffsetMap.spacing {
                            sourceOffsets.append(sourcePosition)
                            utf8Offsets.append(utf8Position)
                        }
                        let lead = decoded[cursor]
                        let scalarWidth = lead < 0x80 ? 1 : lead < 0xE0 ? 2 : lead < 0xF0 ? 3 : 4
                        let width = TextBoundaries.width(encoding, in: source, at: index)
                        if lead == 0xEF, decoded[cursor + 1] == 0xBF, decoded[cursor + 2] == 0xBD,
                           !isLiteralReplacement(Array(source[index..<(index + width)])[...], as: encoding) {
                            replacements += 1
                        }
                        cursor += scalarWidth
                        index += width
                        sourcePosition += UInt64(width)
                        utf8Position += UInt64(scalarWidth)
                    }
                    return index == source.count
                }
            }
            guard paired else { throw TextLoadingError.readFailed }
            let encoded = text.withUTF8 { Data($0) }
            utf8Hash.update(encoded)
            try sink.write(contentsOf: encoded)
            read = try await loader.chunkWithSourceBytes(after: current)
        }
        guard sourcePosition == loader.fileSize else { throw TextUTF8ConversionError.sourceChanged }
        if sourceOffsets.last != sourcePosition {
            sourceOffsets.append(sourcePosition)
            utf8Offsets.append(utf8Position)
        }
        try sink.synchronize()
        let map = TextOffsetMap(
            sourceByteCount: sourcePosition, utf8ByteCount: utf8Position,
            sourceOffsets: sourceOffsets, utf8Offsets: utf8Offsets
        )
        return Conversion(
            sourceEncoding: encoding, sourceByteCount: sourcePosition, sourceSHA256: sourceHash.hexDigest(),
            utf8ByteCount: utf8Position, utf8SHA256: utf8Hash.hexDigest(), replacementCount: replacements,
            offsetMap: map
        )
    }

    private static func isLiteralReplacement(_ bytes: ArraySlice<UInt8>, as encoding: TextEncodingKind) -> Bool {
        switch encoding {
        case .utf8: return bytes.elementsEqual("\u{FFFD}".utf8)
        case .utf16LE: return bytes.elementsEqual([0xFD, 0xFF])
        case .utf16BE: return bytes.elementsEqual([0xFF, 0xFD])
        case .utf32LE: return bytes.elementsEqual([0xFD, 0xFF, 0, 0])
        case .utf32BE: return bytes.elementsEqual([0, 0, 0xFF, 0xFD])
        case .windows1252: return false
        case .cp949, .shiftJIS, .eucJP, .gb18030, .big5:
            let index = bytes.startIndex
            let step = TextBoundaries.legacy(encoding, in: bytes, at: index)
            guard !step.invalid, step.width == bytes.count else { return false }
            let scalar = LegacyTextMappings.bundled?.scalar(in: bytes, at: index, width: step.width, encoding: encoding)
            return scalar?.value == 0xFFFD
        }
    }

    // MARK: Backup and replace

    public static func hasBackup(bookID: String, in store: TextUTF8BackupStore) -> Bool {
        store.hasBackup(bookID: bookID)
    }

    /// Backs `fileURL` up as `<bookID>.bak` (renamed into place, so it is either whole or absent),
    /// converts the backup and records the offset map. `fileURL` itself is not touched. The
    /// preparation is marked before the backup exists; the caller clears the marker once its
    /// journal takes over, or discards the preparation.
    /// - Parameter expectedSourceSHA256: The revision the reader showed; any other bytes throw
    ///   `sourceChanged`, so the conversion never reads text the reader did not show.
    public static func prepareConversion(
        of fileURL: URL, bookID: String, encoding: TextEncodingKind?, originalPreferredEncodingID: String?,
        expectedSourceSHA256: String? = nil, store: TextUTF8BackupStore, chunkSize: Int = defaultChunkSize
    ) async throws -> TextUTF8PreparedConversion {
        guard reservations.acquire(directory: store.directory, bookID: bookID) else {
            throw TextUTF8ConversionError.backupExists
        }
        defer { reservations.release(directory: store.directory, bookID: bookID) }
        return try await prepareConversionReserved(
            of: fileURL, bookID: bookID, encoding: encoding, originalPreferredEncodingID: originalPreferredEncodingID,
            expectedSourceSHA256: expectedSourceSHA256, store: store, chunkSize: chunkSize
        )
    }

    private static func prepareConversionReserved(
        of fileURL: URL, bookID: String, encoding: TextEncodingKind?, originalPreferredEncodingID: String?,
        expectedSourceSHA256: String? = nil, store: TextUTF8BackupStore, chunkSize: Int = defaultChunkSize
    ) async throws -> TextUTF8PreparedConversion {
        let files = FileManager.default
        try files.createDirectory(at: store.directory, withIntermediateDirectories: true)
        guard !store.hasJournal(bookID: bookID) else {
            throw TextUTF8ConversionError.backupExists
        }
        // Never delete an existing `.bak` inside `prepareConversion`: a concurrent caller's
        // preparation or a pre-upgrade committed backup may still hold `.preparing`. Only an
        // absent backup state (no `.bak`/`.map`/`.json`) is safe to start fresh, and we clean
        // only working copies + stale marker (never unlinking `.bak`).
        switch store.backupState(bookID: bookID) {
        case .absent:
            try store.removePreparedCopies(bookID: bookID)
            if store.isPreparing(bookID: bookID) {
                try store.clearPreparing(bookID: bookID)
            }
        case .intact:
            throw TextUTF8ConversionError.backupExists
        case .damaged, .inaccessible:
            throw TextUTF8ConversionError.backupDamaged
        }
        try store.markPreparing(bookID: bookID)
        do {
            let backupPart = store.partURL(for: bookID, "bak")
            let copied = try copyHashing(fileURL, to: backupPart)
            if let expectedSourceSHA256, copied.sha256 != expectedSourceSHA256 {
                throw TextUTF8ConversionError.sourceChanged
            }
            // Publish `.bak` exclusively with `link(2)` so a concurrent process cannot have its `.bak` overwritten.
            let backupDestination = store.backupURL(for: bookID)
            guard link(backupPart.path, backupDestination.path) == 0 else {
                throw errno == EEXIST ? TextUTF8ConversionError.backupExists : TextUTF8ConversionError.writeFailed(errno)
            }
            try? TextUTF8BackupStore.remove(backupPart)
            let converted = store.partURL(for: bookID, "utf8")
            let convertedTemp = store.partURL(for: bookID, "utf8.tmp")
            let loader = try FileTextChunkLoader(
                fileURL: store.backupURL(for: bookID), encodingOverride: encoding,
                chunkSize: min(chunkSize, FileTextChunkLoader.maximumChunkSize)
            )
            let conversion: Conversion
            do {
                conversion = try await write(loader, to: convertedTemp)
                await loader.close()
                try replace(convertedTemp, over: converted)
            } catch {
                await loader.close()
                try? TextUTF8BackupStore.remove(convertedTemp)
                throw error
            }
            guard conversion.sourceSHA256 == copied.sha256, conversion.sourceByteCount == copied.size else {
                throw TextUTF8ConversionError.sourceChanged
            }
            let isByteIdentical = conversion.utf8ByteCount == conversion.sourceByteCount
                && conversion.utf8SHA256 == conversion.sourceSHA256
            let mapData = isByteIdentical ? nil : conversion.offsetMap.encoded()
            let info = TextUTF8BackupInfo(
                bookID: bookID, sourceEncodingID: conversion.sourceEncoding.rawValue,
                sourceByteCount: conversion.sourceByteCount, sourceSHA256: conversion.sourceSHA256,
                utf8ByteCount: conversion.utf8ByteCount, utf8SHA256: conversion.utf8SHA256,
                originalPreferredEncodingID: originalPreferredEncodingID,
                // Whole seconds survive the JSON round trip exactly.
                replacementCount: conversion.replacementCount,
                createdAt: Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)),
                offsetMapSHA256: mapData.map { TextSHA256.hexDigest(of: $0) }
            )
            guard let mapData else {
                // Nothing to replace or keep. A marker left by a failed removal is retried at launch.
                try? store.discardPreparation(bookID: bookID)
                return TextUTF8PreparedConversion(info: info, convertedFileURL: converted, remapper: nil)
            }
            try mapData.write(to: store.mapURL(for: bookID), options: .atomic)
            try store.writeInfo(info)
            return TextUTF8PreparedConversion(
                info: info, convertedFileURL: converted, remapper: try store.remapper(bookID: bookID)
            )
        } catch {
            try? store.discardPreparation(bookID: bookID)
            throw error
        }
    }

    /// Replaces `fileURL` with the converted copy, only while `fileURL` holds exactly the original
    /// bytes (else `sourceChanged`, and nothing is touched); see `replaceVerified`.
    public static func commit(
        _ prepared: TextUTF8PreparedConversion, replacing fileURL: URL, transactionID: UUID = UUID()
    ) throws {
        let info = prepared.info
        try replaceVerified(
            fileURL, holding: (info.sourceByteCount, info.sourceSHA256), with: prepared.convertedFileURL,
            holding: (info.utf8ByteCount, info.utf8SHA256), transactionID: transactionID
        )
    }

    /// Drops a prepared conversion that was not committed, with its backup. Throws when a file
    /// cannot be removed; its preparation marker then stays, so the next launch drops it.
    public static func discard(_ prepared: TextUTF8PreparedConversion, store: TextUTF8BackupStore) throws {
        try store.discardPreparation(bookID: prepared.info.bookID)
    }

    /// Backup, convert and replace in one call. The backup stays for `restoreFromBackup`.
    @discardableResult
    public static func convertInPlace(
        _ fileURL: URL, bookID: String, encoding: TextEncodingKind?, originalPreferredEncodingID: String? = nil,
        store: TextUTF8BackupStore, chunkSize: Int = defaultChunkSize
    ) async throws -> TextUTF8PreparedConversion {
        guard reservations.acquire(directory: store.directory, bookID: bookID) else {
            throw TextUTF8ConversionError.backupExists
        }
        defer { reservations.release(directory: store.directory, bookID: bookID) }
        let prepared = try await prepareConversionReserved(
            of: fileURL, bookID: bookID, encoding: encoding, originalPreferredEncodingID: originalPreferredEncodingID,
            store: store, chunkSize: chunkSize
        )
        guard !prepared.isByteIdentical else { return prepared }
        let info = prepared.info
        let journal = TextConversionJournal(
            kind: .convert, bookID: bookID, transactionID: UUID(),
            fromByteCount: info.sourceByteCount, fromSHA256: info.sourceSHA256,
            toByteCount: info.utf8ByteCount, toSHA256: info.utf8SHA256,
            toEncodingID: TextEncodingKind.utf8.rawValue,
            destinationFileName: fileURL.lastPathComponent
        )
        do {
            try store.writeJournal(journal)
            try commit(prepared, replacing: fileURL, transactionID: journal.transactionID)
        } catch {
            try? discard(prepared, store: store)
            try? removeStaging(for: fileURL, transactionID: journal.transactionID)
            try? store.removeJournal(bookID: bookID)
            throw error
        }
        // The live file has been atomically replaced. Keep the journal if cleanup fails so
        // recovery treats the backup as committed rather than discarding it as an orphan.
        do {
            try removeStaging(for: fileURL, transactionID: journal.transactionID)
            try store.removePreparedCopies(bookID: bookID)
            try store.clearPreparing(bookID: bookID)
            try store.removeJournal(bookID: bookID)
        } catch {
            // Do not report failure after the live file has already been replaced.
        }
        return prepared
    }

    /// Copies the backup to a temporary file and checks it against the recorded hash.
    public static func prepareRestore(bookID: String, store: TextUTF8BackupStore) throws -> TextUTF8PreparedRestore {
        guard reservations.acquire(directory: store.directory, bookID: bookID) else {
            throw TextUTF8ConversionError.sourceChanged
        }
        defer { reservations.release(directory: store.directory, bookID: bookID) }
        return try prepareRestoreReserved(bookID: bookID, store: store)
    }

    private static func prepareRestoreReserved(bookID: String, store: TextUTF8BackupStore) throws -> TextUTF8PreparedRestore {
        guard !store.hasJournal(bookID: bookID) else { throw TextUTF8ConversionError.backupExists }
        switch store.backupState(bookID: bookID) {
        case .absent: throw TextUTF8ConversionError.noBackup
        case .damaged, .inaccessible: throw TextUTF8ConversionError.backupDamaged
        case .intact: break
        }
        let info = try store.info(bookID: bookID)
        let remapper = try store.remapper(bookID: bookID)
        let part = store.partURL(for: bookID, "restore")
        do {
            let copied = try copyHashing(store.backupURL(for: bookID), to: part)
            guard copied.sha256 == info.sourceSHA256, copied.size == info.sourceByteCount else {
                throw TextUTF8ConversionError.backupDamaged
            }
        } catch {
            try? FileManager.default.removeItem(at: part)
            throw error
        }
        return TextUTF8PreparedRestore(info: info, restoredFileURL: part, remapper: remapper)
    }

    /// Puts the original back over `fileURL`, only while `fileURL` holds exactly the converted
    /// bytes (else `sourceChanged`: a later edit is never overwritten, and the backup stays).
    public static func commit(
        _ prepared: TextUTF8PreparedRestore, replacing fileURL: URL, transactionID: UUID = UUID()
    ) throws {
        let info = prepared.info
        try replaceVerified(
            fileURL, holding: (info.utf8ByteCount, info.utf8SHA256), with: prepared.restoredFileURL,
            holding: (info.sourceByteCount, info.sourceSHA256), transactionID: transactionID
        )
    }

    /// Puts the original back over `fileURL` atomically and removes the backup.
    @discardableResult
    public static func restoreFromBackup(
        bookID: String, store: TextUTF8BackupStore, to fileURL: URL
    ) throws -> TextUTF8BackupInfo {
        guard reservations.acquire(directory: store.directory, bookID: bookID) else {
            throw TextUTF8ConversionError.sourceChanged
        }
        defer { reservations.release(directory: store.directory, bookID: bookID) }
        let prepared = try prepareRestoreReserved(bookID: bookID, store: store)
        let info = prepared.info
        let transactionID = UUID()
        do {
            try commit(prepared, replacing: fileURL, transactionID: transactionID)
        } catch {
            try? FileManager.default.removeItem(at: prepared.restoredFileURL)
            try? removeStaging(for: fileURL, transactionID: transactionID)
            throw error
        }
        try? removeStaging(for: fileURL, transactionID: transactionID)
        try store.removeBackup(bookID: bookID)
        return info
    }

    /// SHA-256 and size of a file, read in bounded blocks.
    public static func digest(of url: URL) throws -> (size: UInt64, sha256: String) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = TextSHA256()
        var size: UInt64 = 0
        while let block = try handle.read(upToCount: copyBlock), !block.isEmpty {
            try Task.checkCancellation()
            hash.update(block)
            size += UInt64(block.count)
        }
        return (size, hash.hexDigest())
    }

    private static func copyHashing(_ source: URL, to destination: URL) throws -> (size: UInt64, sha256: String) {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        try? FileManager.default.removeItem(at: destination)
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw TextUTF8ConversionError.writeFailed(errno)
        }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        var hash = TextSHA256()
        var size: UInt64 = 0
        while let block = try input.read(upToCount: copyBlock), !block.isEmpty {
            try Task.checkCancellation()
            hash.update(block)
            try output.write(contentsOf: block)
            size += UInt64(block.count)
        }
        try output.synchronize()
        return (size, hash.hexDigest())
    }

    /// Throws `sourceChanged` unless `url` holds exactly `byteCount` bytes hashing to `sha256`.
    public static func verifyContent(of url: URL, byteCount: UInt64, sha256: String) throws {
        guard TextUTF8BackupStore.regularSize(url) == byteCount else { throw TextUTF8ConversionError.sourceChanged }
        let actual: (size: UInt64, sha256: String)
        do {
            actual = try digest(of: url)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw TextUTF8ConversionError.sourceChanged
        }
        guard actual.size == byteCount, actual.sha256 == sha256 else { throw TextUTF8ConversionError.sourceChanged }
    }

    /// The staging file of replacement `transactionID` of `fileURL`: hidden, next to it (so the
    /// final rename never crosses a volume) and named by the transaction, so its journal's
    /// recovery can remove it.
    public static func stagingURL(for fileURL: URL, transactionID: UUID) -> URL {
        fileURL.deletingLastPathComponent()
            .appendingPathComponent(".\(fileURL.lastPathComponent).\(transactionID.uuidString).textstage")
    }

    public static func removeStaging(for fileURL: URL, transactionID: UUID) throws {
        try TextUTF8BackupStore.remove(stagingURL(for: fileURL, transactionID: transactionID))
    }

    /// The live file's identity and metadata from `lstat`, with nanosecond modification and
    /// change times: a rewrite, a replacement or any write between two reads changes at least one.
    /// The change time cannot be set back by a writer, so an edit that restores the modification
    /// time is still seen. Anything but a regular file is rejected.
    struct LiveFileState: Equatable {
        let device: UInt64
        let inode: UInt64
        let size: UInt64
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ url: URL) throws {
            var attributes = stat()
            // S_IFMT / S_IFREG, spelled out: Glibc and Darwin import the macros with different types.
            guard lstat(url.path, &attributes) == 0, (attributes.st_mode & 0o170000) == 0o100000 else {
                throw TextUTF8ConversionError.sourceChanged
            }
            device = UInt64(truncatingIfNeeded: attributes.st_dev)
            inode = UInt64(truncatingIfNeeded: attributes.st_ino)
            size = UInt64(clamping: attributes.st_size)
            #if canImport(Darwin)
            modifiedSeconds = Int(attributes.st_mtimespec.tv_sec)
            modifiedNanoseconds = Int(attributes.st_mtimespec.tv_nsec)
            changedSeconds = Int(attributes.st_ctimespec.tv_sec)
            changedNanoseconds = Int(attributes.st_ctimespec.tv_nsec)
            #else
            modifiedSeconds = Int(attributes.st_mtim.tv_sec)
            modifiedNanoseconds = Int(attributes.st_mtim.tv_nsec)
            changedSeconds = Int(attributes.st_ctim.tv_sec)
            changedNanoseconds = Int(attributes.st_ctim.tv_nsec)
            #endif
        }
    }

    /// Replaces `destination`, which must hold `expected`, with `candidate`, which must hold
    /// `replacement`: first stages the candidate next to `destination` and checks the staged
    /// copy, then hashes the live file and checks its identity once more right before the rename.
    /// Anything unexpected throws before the rename and removes the staging file. The rename
    /// stays on one volume, so the destination is the old file or the whole new one, never a mix.
    static func replaceVerified(
        _ destination: URL, holding expected: (byteCount: UInt64, sha256: String), with candidate: URL,
        holding replacement: (byteCount: UInt64, sha256: String), transactionID: UUID
    ) throws {
        let staged = stagingURL(for: destination, transactionID: transactionID)
        do {
            let copied = try copyHashing(candidate, to: staged)
            guard copied.size == replacement.byteCount, copied.sha256 == replacement.sha256 else {
                throw TextUTF8ConversionError.backupDamaged
            }
            let before = try LiveFileState(destination)
            try verifyContent(of: destination, byteCount: expected.byteCount, sha256: expected.sha256)
            guard try LiveFileState(destination) == before else { throw TextUTF8ConversionError.sourceChanged }
            try replace(staged, over: destination)
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
        // After the rename nothing may throw; a candidate left by a failure (or a crash) here is
        // removed by the journal's cleanup (`TextUTF8BackupStore.removePreparedCopies`).
        try? FileManager.default.removeItem(at: candidate)
    }

    /// rename(2): the destination is either the old file or the whole new one, never a mix.
    static func replace(_ source: URL, over destination: URL) throws {
        guard rename(source.path, destination.path) == 0 else { throw TextUTF8ConversionError.writeFailed(errno) }
    }
}
