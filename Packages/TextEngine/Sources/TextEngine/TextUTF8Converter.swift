import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum TextUTF8ConversionError: Error, Equatable, Sendable {
    case alreadyUTF8
    case backupExists
    case noBackup
    case backupDamaged
    case sourceChanged
    case writeFailed(Int32)
}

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

public struct TextOffsetRemapper: Sendable {
    public let map: TextOffsetMap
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

public struct TextUTF8BackupInfo: Codable, Sendable, Equatable {
    public let bookID: String
    public let sourceEncodingID: String
    public let sourceByteCount: UInt64
    public let sourceSHA256: String
    public let utf8ByteCount: UInt64
    public let utf8SHA256: String
    public let originalPreferredEncodingID: String?
    public let replacementCount: Int
    public let createdAt: Date
    var offsetMapSHA256: String? = nil
}

// Keep the journal from before replacement until the record is saved and, on restore, the backup is gone.
public struct TextConversionJournal: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case convert, restore }
    public enum Resolution: Equatable, Sendable {
        case apply
        case alreadyApplied
        case abandon
        case conflict
    }

    public let kind: Kind
    public let bookID: String
    // Store this with the record so replay can detect an applied update without content hashes.
    public let transactionID: UUID
    public let fromByteCount: UInt64
    public let fromSHA256: String
    public let toByteCount: UInt64
    public let toSHA256: String
    public let toEncodingID: String?
    // Untrusted on replay; resolve only through `destinationURL(in:)`.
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

    public func replacing(fileNamed name: String) -> TextConversionJournal {
        TextConversionJournal(
            kind: kind, bookID: bookID, transactionID: transactionID, fromByteCount: fromByteCount,
            fromSHA256: fromSHA256, toByteCount: toByteCount, toSHA256: toSHA256, toEncodingID: toEncodingID,
            destinationFileName: name
        )
    }

    public func destinationURL(in directory: URL) -> URL? {
        guard let name = destinationFileName, !name.contains("/"), !name.contains("\0"),
              name.hasPrefix("\(bookID)."), name.count > bookID.count + 1,
              !name.dropFirst(bookID.count + 1).contains(".") else { return nil }
        return directory.appendingPathComponent(name)
    }

    public func stagingURL(in directory: URL) -> URL? {
        destinationURL(in: directory).map { TextUTF8Converter.stagingURL(for: $0, transactionID: transactionID) }
    }

    public func resolve(fileSHA256: String?, recordApplied: Bool) -> Resolution {
        if recordApplied { return fileSHA256 == toSHA256 ? .alreadyApplied : .conflict }
        if fileSHA256 == toSHA256 { return .apply }
        if fileSHA256 == fromSHA256 { return .abandon }
        return .conflict
    }
}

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

    public func remapper(bookID: String) throws -> TextOffsetRemapper {
        try remapper(for: info(bookID: bookID))
    }

    private func remapper(for info: TextUTF8BackupInfo) throws -> TextOffsetRemapper {
        guard let encoding = TextEncodingKind(rawValue: info.sourceEncodingID) else {
            throw TextUTF8ConversionError.backupDamaged
        }
        return TextOffsetRemapper(map: try offsetMap(for: info), sourceFileURL: backupURL(for: info.bookID), encoding: encoding)
    }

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

    public static func removeFile(_ url: URL) throws { try remove(url) }

    static func remove(_ url: URL) throws {
        guard unlink(url.path) == 0 || errno == ENOENT else { throw TextUTF8ConversionError.writeFailed(errno) }
    }

    public func hasJournal(bookID: String) -> Bool {
        FileManager.default.fileExists(atPath: journalURL(for: bookID).path)
    }

    public func journalExists(bookID: String) throws -> Bool {
        var attributes = stat()
        if lstat(journalURL(for: bookID).path, &attributes) == 0 { return true }
        let code = errno
        if code == ENOENT { return false }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    public func journal(bookID: String) -> TextConversionJournal? {
        guard let data = try? Data(contentsOf: journalURL(for: bookID)),
              let journal = try? JSONDecoder().decode(TextConversionJournal.self, from: data),
              journal.bookID == bookID else { return nil }
        return journal
    }

    // Mark before creating the backup so recovery can find an orphan without a journal.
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

    public func preparingBookIDs() -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        return names.filter { $0.hasSuffix(".preparing") }.map { String($0.dropLast(".preparing".count)) }.sorted()
    }

    public func removeRestoreCopy(bookID: String) throws {
        try Self.remove(partURL(for: bookID, "restore"))
    }

    // Call before removing the journal, which keeps this cleanup retryable.
    public func removePreparedCopies(bookID: String) throws {
        for purpose in ["bak", "utf8", "utf8.tmp", "restore"] { try Self.remove(partURL(for: bookID, purpose)) }
    }

    public func restoreCopyBookIDs() -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        let suffix = ".restore.part"
        return names.filter { $0.hasSuffix(suffix) }.map { String($0.dropLast(suffix.count)) }.sorted()
    }

    public func discardPreparation(bookID: String) throws {
        try removeBackup(bookID: bookID)
        try clearPreparing(bookID: bookID)
    }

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

public struct TextUTF8PreparedConversion: Sendable {
    public let info: TextUTF8BackupInfo
    public let convertedFileURL: URL
    public let remapper: TextOffsetRemapper?
    public var isByteIdentical: Bool { remapper == nil }
}

public struct TextUTF8PreparedRestore: Sendable {
    public let info: TextUTF8BackupInfo
    public let restoredFileURL: URL
    public let remapper: TextOffsetRemapper
}

// Use the reader's loader so scalars split across blocks decode exactly as displayed.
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
        var read = try await loader.chunkWithSourceBytes(after: nil, includeLineStarts: false)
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
            read = try await loader.chunkWithSourceBytes(after: current, includeLineStarts: false)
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

    public static func hasBackup(bookID: String, in store: TextUTF8BackupStore) -> Bool {
        store.hasBackup(bookID: bookID)
    }

    // Clear the preparation marker only after a journal takes over, or discard.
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
            // `link(2)` publishes `.bak` exclusively; rename would overwrite another process's backup.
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
                replacementCount: conversion.replacementCount,
                // Whole seconds survive the JSON round trip exactly.
                createdAt: Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)),
                offsetMapSHA256: mapData.map { TextSHA256.hexDigest(of: $0) }
            )
            guard let mapData else {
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

    public static func commit(
        _ prepared: TextUTF8PreparedConversion, replacing fileURL: URL, transactionID: UUID = UUID()
    ) throws {
        let info = prepared.info
        try replaceVerified(
            fileURL, holding: (info.sourceByteCount, info.sourceSHA256), with: prepared.convertedFileURL,
            holding: (info.utf8ByteCount, info.utf8SHA256), transactionID: transactionID
        )
    }

    public static func discard(_ prepared: TextUTF8PreparedConversion, store: TextUTF8BackupStore) throws {
        try store.discardPreparation(bookID: prepared.info.bookID)
    }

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
        // Keep the journal on cleanup failure so recovery knows the backup is committed.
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

    public static func commit(
        _ prepared: TextUTF8PreparedRestore, replacing fileURL: URL, transactionID: UUID = UUID()
    ) throws {
        let info = prepared.info
        try replaceVerified(
            fileURL, holding: (info.utf8ByteCount, info.utf8SHA256), with: prepared.restoredFileURL,
            holding: (info.sourceByteCount, info.sourceSHA256), transactionID: transactionID
        )
    }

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

    public static func digest(of url: URL) throws -> (size: UInt64, sha256: String) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try digest(of: handle)
    }

    private static func digest(of handle: FileHandle) throws -> (size: UInt64, sha256: String) {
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

    public static func verifyContent(of url: URL, byteCount: UInt64, sha256: String) throws {
        guard TextUTF8BackupStore.regularSize(url) == byteCount else { throw TextUTF8ConversionError.sourceChanged }
        try verifyContent(byteCount: byteCount, sha256: sha256) { try digest(of: url) }
    }

    private static func verifyContent(
        byteCount: UInt64, sha256: String, digest: () throws -> (size: UInt64, sha256: String)
    ) throws {
        let actual: (size: UInt64, sha256: String)
        do {
            actual = try digest()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw TextUTF8ConversionError.sourceChanged
        }
        guard actual.size == byteCount, actual.sha256 == sha256 else { throw TextUTF8ConversionError.sourceChanged }
    }

    // Stage on the destination's volume so rename is atomic.
    public static func stagingURL(for fileURL: URL, transactionID: UUID) -> URL {
        fileURL.deletingLastPathComponent()
            .appendingPathComponent(".\(fileURL.lastPathComponent).\(transactionID.uuidString).textstage")
    }

    public static func removeStaging(for fileURL: URL, transactionID: UUID) throws {
        try TextUTF8BackupStore.remove(stagingURL(for: fileURL, transactionID: transactionID))
    }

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
            guard lstat(url.path, &attributes) == 0 else { throw TextUTF8ConversionError.sourceChanged }
            try self.init(attributes)
        }

        init(descriptor: Int32) throws {
            var attributes = stat()
            guard fstat(descriptor, &attributes) == 0 else { throw TextUTF8ConversionError.sourceChanged }
            try self.init(attributes)
        }

        private init(_ attributes: stat) throws {
            // S_IFMT / S_IFREG, spelled out: Glibc and Darwin import the macros with different types.
            guard (attributes.st_mode & 0o170000) == 0o100000 else {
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

    static func replaceVerified(
        _ destination: URL, holding expected: (byteCount: UInt64, sha256: String), with candidate: URL,
        holding replacement: (byteCount: UInt64, sha256: String), transactionID: UUID,
        beforeFinalIdentityCheck: (() throws -> Void)? = nil
    ) throws {
        let staged = stagingURL(for: destination, transactionID: transactionID)
        do {
            let copied = try copyHashing(candidate, to: staged)
            guard copied.size == replacement.byteCount, copied.sha256 == replacement.sha256 else {
                throw TextUTF8ConversionError.backupDamaged
            }
            let descriptor = open(destination.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard descriptor >= 0 else { throw TextUTF8ConversionError.sourceChanged }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            // Writers must lock the live inode and recheck its path before editing; flock cannot stop uncoordinated renames.
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                let code = errno
                throw code == EWOULDBLOCK ? TextUTF8ConversionError.sourceChanged : .writeFailed(code)
            }
            let before = try LiveFileState(descriptor: descriptor)
            guard before.size == expected.byteCount, try LiveFileState(destination) == before else {
                throw TextUTF8ConversionError.sourceChanged
            }
            try verifyContent(byteCount: expected.byteCount, sha256: expected.sha256) { try digest(of: handle) }
            try beforeFinalIdentityCheck?()
            guard try LiveFileState(destination) == before else { throw TextUTF8ConversionError.sourceChanged }
            try replace(staged, over: destination)
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
        // The rename is the commit point; the journal can retry candidate cleanup.
        try? FileManager.default.removeItem(at: candidate)
    }

    static func replace(_ source: URL, over destination: URL) throws {
        guard rename(source.path, destination.path) == 0 else { throw TextUTF8ConversionError.writeFailed(errno) }
    }
}
