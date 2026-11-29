import Foundation

/// Converts Mobipocket / Kindle books (PalmDB containers) into a `ConvertedBook`.
///
/// Supported:
/// - PalmDB `BOOKMOBI` (MOBI, AZW, PRC) and `TEXtREAd` (PalmDOC .pdb) containers.
/// - Text records stored uncompressed (1) or PalmDOC LZ77-compressed (2), trailing entries removed.
/// - MOBI header and EXTH metadata: title (full name / EXTH 503), authors (EXTH 100), language
///   (EXTH 524), cover (EXTH 201).
/// - MOBI 6 HTML: `<mbp:pagebreak>` chapters, `filepos` links, `recindex` images.
/// - Combined MOBI+KF8 files: the MOBI 6 part is read.
/// - Unindexed AZW3 / KF8 with PalmDOC or no compression: HTML from FDST flow 0, `kindle:embed`
///   raster images; `kindle:pos` links keep only their text. Indexed SKEL/FRAG layouts are rejected.
///
/// Rejected with an error:
/// - Any DRM (`encryptionType != 0`): `ConvertedBookError.drmProtected`; never decrypted.
/// - HUFF/CDIC compression (17480), other compression types, and other PalmDB book types
///   (eReader, Plucker …): `ConvertedBookError.unsupported`.
public enum MOBIParser {
    public static func convert(fileURL: URL, limits: ConvertedBookLimits = .standard) throws -> ConvertedBook {
        try convert(data: limits.readInput(fileURL), limits: limits)
    }

    public static func convert(data: Data, limits: ConvertedBookLimits = .standard) throws -> ConvertedBook {
        guard UInt64(data.count) <= limits.maxInputBytes else { throw ConvertedBookError.limitExceeded("파일 크기") }
        let database = try PalmDatabase(data)
        switch database.typeCreator {
        case "BOOKMOBI":
            var book = try MOBIBook(database: database, limits: limits)
            return try book.convert()
        case "TEXtREAd":
            return try palmDOC(database, limits: limits)
        default:
            if database.typeCreator.hasPrefix("PNRd") || database.typeCreator.hasSuffix("PPrs") {
                throw ConvertedBookError.unsupported("eReader PDB")
            }
            throw ConvertedBookError.unsupported("PalmDB 형식 \(database.typeCreator)")
        }
    }

    public static func chapterSource(
        fileURL: URL, limits: ConvertedBookLimits = .standard, checkpoint: @escaping () async throws -> Void
    ) async throws -> ConvertedChapterSource {
        try await chapterSource(source: ZipFile(url: fileURL), limits: limits, checkpoint: checkpoint)
    }

    static func chapterSource(
        source: any RandomAccessByteSource, limits: ConvertedBookLimits = .standard,
        checkpoint: @escaping () async throws -> Void
    ) async throws -> ConvertedChapterSource {
        guard source.byteCount <= limits.maxInputBytes else { throw ConvertedBookError.limitExceeded("파일 크기") }
        try await checkpoint()
        let database = try PalmDatabase(source: source)
        switch database.typeCreator {
        case "BOOKMOBI":
            let book = try MOBIBook(database: database, limits: limits)
            return try await book.chapterSource(checkpoint: checkpoint)
        case "TEXtREAd":
            let input = try palmDOCInput(database)
            let text = try await decompressText(input, in: database, limits: limits, checkpoint: checkpoint)
            let (paragraphs, ranges) = try palmDOCPlan(text, limits: limits)
            return ConvertedChapterSource(count: ranges.count) { palmDOCChapter(paragraphs[ranges[$0]], index: $0) }
        default:
            throw ConvertedBookError.unsupported("PalmDB 형식 \(database.typeCreator)")
        }
    }

    // MARK: PalmDOC

    private static func palmDOC(_ database: PalmDatabase, limits: ConvertedBookLimits) throws -> ConvertedBook {
        let bytes = try decompressText(palmDOCInput(database), in: database, limits: limits)
        let (paragraphs, ranges) = try palmDOCPlan(bytes, limits: limits)
        let chapters = ranges.enumerated().map { palmDOCChapter(paragraphs[$1], index: $0) }
        let title = database.name.isEmpty ? (chapters.first?.title ?? "") : database.name
        return ConvertedBook(
            title: title, chapters: chapters,
            toc: chapters.enumerated().map { ConvertedBook.TOCEntry(title: $1.title, depth: 0, chapterIndex: $0) }
        )
    }

    private static func palmDOCInput(_ database: PalmDatabase) throws -> TextInput {
        let header = try database.record(0)
        guard header.count >= 16 else { throw ConvertedBookError.damaged("PalmDOC 헤더") }
        let compression = header.uint16(at: 0)
        let recordCount = Int(header.uint16(at: 8))
        guard recordCount < database.count else { throw ConvertedBookError.damaged("PalmDOC 레코드 수") }
        return TextInput(records: 1..<(1 + recordCount), compression: compression,
                         trailingFlags: 0, length: Int(header.uint32(at: 4)))
    }

    private static func palmDOCPlan(
        _ bytes: [UInt8], limits: ConvertedBookLimits
    ) throws -> ([String], [Range<Int>]) {
        let text = String(validatingUTF8Bytes: bytes) ?? ConvertedTextDecoding.decode(bytes, charset: "windows-1252") ?? ""
        let paragraphs = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n")
            .map { XHTMLText.collapsed(String($0)) }.filter { !$0.isEmpty }
        guard !paragraphs.isEmpty else { throw ConvertedBookError.empty }
        let chapterBytes = max(64 * 1_024, limits.maxTextBytes / max(1, limits.maxChapters))
        var ranges: [Range<Int>] = []
        var start = 0, size = 0
        for (index, paragraph) in paragraphs.enumerated() {
            try Task.checkCancellation()
            size += XHTMLText.escape(paragraph).utf8.count + 8
            if size >= chapterBytes {
                ranges.append(start..<(index + 1))
                start = index + 1
                size = 0
            }
        }
        if start < paragraphs.count { ranges.append(start..<paragraphs.count) }
        guard ranges.count <= limits.maxChapters else { throw ConvertedBookError.limitExceeded("장 수") }
        return (paragraphs, ranges)
    }

    private static func palmDOCChapter(_ paragraphs: ArraySlice<String>, index: Int) -> ConvertedBook.Chapter {
        let title = paragraphs.first.map { XHTMLText.shortTitle($0, limit: 40) } ?? "\(index + 1)장"
        return ConvertedBook.Chapter(title: title, body: paragraphs.map { "<p>" + XHTMLText.escape($0) + "</p>\n" }.joined())
    }

    // MARK: Decompression

    fileprivate struct TextInput {
        let records: Range<Int>
        let compression: UInt16
        let trailingFlags: UInt16
        let length: Int

        func capacity(limits: ConvertedBookLimits) throws -> Int {
            switch compression {
        case 1, 2: break
        case 17480: throw ConvertedBookError.unsupported("HUFF/CDIC 압축")
        default: throw ConvertedBookError.unsupported("압축 방식 \(compression)")
            }
            guard length <= limits.maxTextBytes, limits.maxTextBytes > 0 else {
                throw ConvertedBookError.limitExceeded("본문 크기")
            }
            return length > 0 ? length : limits.maxTextBytes
        }

        func append(_ index: Int, from database: PalmDatabase, to output: inout [UInt8], limit cap: Int) throws {
            try Task.checkCancellation()
            var record = [UInt8](try database.record(index))
            record.removeLast(min(record.count, trailingEntriesSize(record, flags: trailingFlags)))
            if compression == 1 {
                output += record.prefix(cap - output.count)
            } else {
                do {
                    try PalmDOCLZ77.decompress(record, into: &output, limit: cap)
                } catch PalmDOCLZ77.Error.corrupted {
                    throw ConvertedBookError.damaged("PalmDOC 레코드 \(index)")
                }
            }
        }

        func validate(_ count: Int, capacity: Int) throws {
            if length > 0, count != length { throw ConvertedBookError.damaged("PalmDOC 본문 길이") }
            if length == 0, count == capacity { throw ConvertedBookError.limitExceeded("본문 크기") }
        }
    }

    fileprivate static func decompressText(
        _ input: TextInput, in database: PalmDatabase, limits: ConvertedBookLimits
    ) throws -> [UInt8] {
        let capacity = try input.capacity(limits: limits)
        var output: [UInt8] = []
        output.reserveCapacity(min(capacity, 16 * 1_024 * 1_024))
        for index in input.records {
            guard output.count < capacity else { break }
            try input.append(index, from: database, to: &output, limit: capacity)
        }
        try input.validate(output.count, capacity: capacity)
        return output
    }

    fileprivate static func decompressText(
        _ input: TextInput, in database: PalmDatabase, limits: ConvertedBookLimits, checkpoint: () async throws -> Void
    ) async throws -> [UInt8] {
        let capacity = try input.capacity(limits: limits)
        var output: [UInt8] = []
        output.reserveCapacity(min(capacity, 16 * 1_024 * 1_024))
        var nextCheckpoint = 0
        for index in input.records {
            guard output.count < capacity else { break }
            if output.count >= nextCheckpoint {
                try await checkpoint()
                nextCheckpoint = output.count + 256 * 1_024
            }
            try input.append(index, from: database, to: &output, limit: capacity)
        }
        try input.validate(output.count, capacity: capacity)
        return output
    }

    /// Bytes of the trailing entries MOBI appends to each text record (extra data flags).
    static func trailingEntriesSize(_ record: [UInt8], flags: UInt16) -> Int {
        var size = 0
        var bits = flags >> 1
        while bits != 0 {
            if bits & 1 != 0 {
                // A backward-encoded variable-width integer at the end of the remaining bytes.
                var value = 0, shift = 0, position = record.count - size
                while position > 0 {
                    let byte = record[position - 1]
                    value |= Int(byte & 0x7F) << shift
                    shift += 7
                    position -= 1
                    if byte & 0x80 != 0 || shift >= 28 { break }
                }
                size += value
                if size >= record.count { return record.count }
            }
            bits >>= 1
        }
        if flags & 1 != 0, size < record.count {
            size += Int(record[record.count - size - 1] & 0x3) + 1
        }
        return min(size, record.count)
    }
}

/// PalmDOC's LZ77 variant (compression type 2).
public enum PalmDOCLZ77 {
    public enum Error: Swift.Error, Equatable { case corrupted }

    /// Appends the decompressed `input` to `output`, never letting it grow past `limit`.
    public static func decompress(_ input: [UInt8], into output: inout [UInt8], limit: Int) throws {
        let recordStart = output.count
        var index = 0
        while index < input.count, output.count < limit {
            if index.isMultiple(of: 4096) { try Task.checkCancellation() }
            let byte = input[index]
            index += 1
            switch byte {
            case 0x01...0x08:
                let count = Int(byte)
                guard index + count <= input.count else { throw Error.corrupted }
                output += input[index..<(index + count)].prefix(limit - output.count)
                index += count
            case 0x00, 0x09...0x7F:
                output.append(byte)
            case 0xC0...0xFF:
                output.append(0x20)
                if output.count < limit { output.append(byte ^ 0x80) }
            default:
                guard index < input.count else { throw Error.corrupted }
                let pair = (Int(byte) << 8 | Int(input[index])) & 0x3FFF
                index += 1
                let distance = pair >> 3
                let length = (pair & 0x7) + 3
                guard distance > 0, distance <= output.count - recordStart else { throw Error.corrupted }
                // Byte by byte: the source may overlap the bytes being produced.
                var source = output.count - distance
                for _ in 0..<length where output.count < limit {
                    output.append(output[source])
                    source += 1
                }
            }
        }
    }

    /// Decompresses a whole buffer (at most `limit` bytes of output).
    public static func decompress(_ input: [UInt8], limit: Int = 1 << 26) throws -> [UInt8] {
        var output: [UInt8] = []
        try decompress(input, into: &output, limit: limit)
        return output
    }
}

/// A PalmDB container: header plus record list, every record bounds-checked.
struct PalmDatabase {
    private struct MemorySource: RandomAccessByteSource {
        let data: Data
        var byteCount: UInt64 { UInt64(data.count) }
        func read(at offset: UInt64, count: Int) throws -> Data {
            let start = data.startIndex + Int(offset)
            return data.subdata(in: start..<(start + count))
        }
    }

    private let input: ZipInput
    let name: String
    let typeCreator: String
    private let offsets: [Int]

    init(_ data: Data) throws {
        try self.init(source: MemorySource(data: data))
    }

    init(source: any RandomAccessByteSource) throws {
        let input = ZipInput(source)
        guard input.byteCount >= 78 else { throw ConvertedBookError.notRecognized }
        self.input = input
        let bytes = try input.readBytes(at: 0, count: 78, before: input.byteCount)
        let nameBytes = bytes[0..<32].prefix { $0 != 0 }
        name = ConvertedTextDecoding.decode(Array(nameBytes), charset: "windows-1252").map(XHTMLText.collapsed) ?? ""
        typeCreator = String(decoding: bytes[60..<68], as: UTF8.self)
        let count = Int(UInt16(bytes[76]) << 8 | UInt16(bytes[77]))
        guard count > 0, UInt64(78 + count * 8) <= input.byteCount else { throw ConvertedBookError.damaged("PalmDB 레코드 목록") }
        var offsets: [Int] = []
        offsets.reserveCapacity(count)
        let list = try input.readBytes(at: 78, count: count * 8, before: input.byteCount)
        for index in 0..<count {
            let base = index * 8
            let offset = Int(UInt32(list[base]) << 24 | UInt32(list[base + 1]) << 16 | UInt32(list[base + 2]) << 8
                | UInt32(list[base + 3]))
            guard offset >= 78 + count * 8, UInt64(offset) <= input.byteCount, offset >= (offsets.last ?? 0) else {
                throw ConvertedBookError.damaged("PalmDB 레코드 위치")
            }
            offsets.append(offset)
        }
        self.offsets = offsets
    }

    var count: Int { offsets.count }

    func record(_ index: Int) throws -> Data {
        let size = try recordSize(index)
        return try input.read(at: UInt64(offsets[index]), count: size, before: input.byteCount)
    }

    func recordSize(_ index: Int) throws -> Int {
        guard offsets.indices.contains(index) else { throw ConvertedBookError.damaged("PalmDB 레코드 \(index)") }
        let end = index + 1 < offsets.count ? offsets[index + 1] : Int(input.byteCount)
        return end - offsets[index]
    }
}

extension Data {
    func uint16(at offset: Int) -> UInt16 {
        guard offset >= 0, offset + 2 <= count else { return 0 }
        let base = startIndex + offset
        return UInt16(self[base]) << 8 | UInt16(self[base + 1])
    }

    func uint32(at offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= count else { return 0 }
        let base = startIndex + offset
        return UInt32(self[base]) << 24 | UInt32(self[base + 1]) << 16 | UInt32(self[base + 2]) << 8 | UInt32(self[base + 3])
    }
}

extension String {
    /// nil unless `bytes` are valid UTF-8.
    init?(validatingUTF8Bytes bytes: [UInt8]) {
        var scalars = String.UnicodeScalarView()
        var decoder = UTF8()
        var iterator = bytes.makeIterator()
        loop: while true {
            switch decoder.decode(&iterator) {
            case let .scalarValue(scalar): scalars.append(scalar)
            case .emptyInput: break loop
            case .error: return nil
            }
        }
        self = String(scalars)
    }
}

/// One `BOOKMOBI` book: MOBI header, EXTH metadata, text and images.
private struct MOBIBook {
    let database: PalmDatabase
    let limits: ConvertedBookLimits
    let header: Data
    let encoding: UInt32
    let firstImageIndex: Int
    let exth: [UInt32: [Data]]
    private var resources: ConvertedResourceSet

    init(database: PalmDatabase, limits: ConvertedBookLimits) throws {
        self.database = database
        self.limits = limits
        header = try database.record(0)
        guard header.count >= 16 else { throw ConvertedBookError.damaged("MOBI 헤더") }
        // Encryption is decided before anything else is read: DRM books are never decoded.
        guard header.uint16(at: 12) == 0 else { throw ConvertedBookError.drmProtected }
        guard header.count >= 0x84, header[header.startIndex + 16 ..< header.startIndex + 20] == Data("MOBI".utf8) else {
            throw ConvertedBookError.damaged("MOBI 헤더")
        }
        encoding = header.uint32(at: 28)
        let firstImage = header.uint32(at: 0x6C)
        firstImageIndex = firstImage == 0xFFFF_FFFF ? database.count : Int(firstImage)
        var exth: [UInt32: [Data]] = [:]
        let headerLength = Int(header.uint32(at: 20))
        if header.uint32(at: 0x80) & 0x40 != 0 {
            let start = 16 + headerLength
            if start + 12 <= header.count, header[header.startIndex + start ..< header.startIndex + start + 4] == Data("EXTH".utf8) {
                let recordCount = min(Int(header.uint32(at: start + 8)), 4_096)
                var cursor = start + 12
                for _ in 0..<recordCount {
                    let type = header.uint32(at: cursor)
                    let length = Int(header.uint32(at: cursor + 4))
                    guard length >= 8, cursor + length <= header.count else { break }
                    exth[type, default: []].append(header.subdata(in: (header.startIndex + cursor + 8)..<(header.startIndex + cursor + length)))
                    cursor += length
                }
            }
        }
        self.exth = exth
        resources = ConvertedResourceSet(limits: limits)
    }

    private func decode(_ bytes: [UInt8]) -> String {
        encoding == 65001
            ? String(decoding: bytes, as: UTF8.self)
            : (ConvertedTextDecoding.decode(bytes, charset: "windows-1252") ?? "")
    }

    private func string(_ data: Data) -> String { XHTMLText.collapsed(decode([UInt8](data))) }

    private var title: String {
        if let updated = exth[503]?.first.map(string), !updated.isEmpty { return updated }
        let offset = Int(header.uint32(at: 0x54)), length = Int(header.uint32(at: 0x58))
        if length > 0, offset >= 0, offset + length <= header.count {
            let full = string(header.subdata(in: (header.startIndex + offset)..<(header.startIndex + offset + length)))
            if !full.isEmpty { return full }
        }
        return database.name
    }

    private func textInput() throws -> (MOBIParser.TextInput, isKF8: Bool) {
        let headerLength = Int(header.uint32(at: 20))
        let isKF8 = header.uint32(at: 36) >= 8
        if isKF8 {
            // These offsets are relative to the PalmDOC record, not to the MOBI magic.
            for offset in [0xF8, 0xFC] where 16 + headerLength >= offset + 4 && header.count >= offset + 4 {
                if header.uint32(at: offset) != UInt32.max {
                    throw ConvertedBookError.unsupported("AZW3/KF8 색인형 본문(SKEL/FRAG)")
                }
            }
        }
        let trailingFlags: UInt16 = headerLength >= 0xE4 && header.count >= 0xF4 ? header.uint16(at: 0xF2) : 0
        let recordCount = Int(header.uint16(at: 8))
        let textEnd = min(1 + recordCount, database.count, max(1, firstImageIndex))
        let input = MOBIParser.TextInput(
            records: 1..<max(1, textEnd), compression: header.uint16(at: 0), trailingFlags: trailingFlags,
            length: Int(header.uint32(at: 4))
        )
        return (input, isKF8)
    }

    mutating func convert() throws -> ConvertedBook {
        let (input, isKF8) = try textInput()
        let text = try MOBIParser.decompressText(input, in: database, limits: limits)
        var coverPath: String?
        if let offset = exth[201]?.first.map({ $0.uint32(at: 0) }), offset != 0xFFFF_FFFF {
            coverPath = image(recordIndex: Int(offset) + 1)
        }
        let (bytes, ranges) = try parts(text, isKF8: isKF8)
        var plan = ChapterGroups()
        for range in ranges {
            try Task.checkCancellation()
            try plan.append(parse(Data(decode(Array(bytes[range])).utf8)))
        }
        let groups = try plan.finish(limit: limits.maxChapters)
        var chapterByID: [String: Int] = [:]
        for (index, group) in groups.enumerated() {
            for id in ConvertedHTMLSerializer.identifiers(in: group, maxDepth: limits.maxDepth) where chapterByID[id] == nil {
                chapterByID[id] = index
            }
        }
        var chapters: [ConvertedBook.Chapter] = []
        for (index, group) in groups.enumerated() {
            chapters.append(try chapter(group, index: index, resolvesFilepos: !isKF8, chapterByID: chapterByID))
        }
        let authors = (exth[100] ?? []).map(string).filter { !$0.isEmpty }
        let language = exth[524]?.first.map(string).flatMap { $0.isEmpty ? nil : $0 }
        return ConvertedBook(
            title: title, authors: authors, language: language, chapters: chapters,
            toc: chapters.enumerated().map { ConvertedBook.TOCEntry(title: $1.title, depth: 0, chapterIndex: $0) },
            resources: resources.resources, coverPath: coverPath
        )
    }

    func chapterSource(checkpoint: @escaping () async throws -> Void) async throws -> ConvertedChapterSource {
        let (input, isKF8) = try textInput()
        let text = try await MOBIParser.decompressText(input, in: database, limits: limits, checkpoint: checkpoint)
        try await checkpoint()
        let (bytes, ranges) = try parts(text, isKF8: isKF8)
        var plan = ChapterGroups()
        var parts = ranges.makeIterator()
        var index = 0
        var converter = self
        return ConvertedChapterSource(next: {
            while plan.groups.isEmpty {
                guard let range = parts.next() else { return nil }
                try await checkpoint()
                try plan.append(parse(Data(decode(Array(bytes[range])).utf8)))
            }
            guard index < limits.maxChapters else { throw ConvertedBookError.limitExceeded("장 수") }
            defer { index += 1 }
            let group = plan.groups.removeFirst()
            return try converter.chapter(group, index: index, resolvesFilepos: false, chapterByID: [:], textOnly: true)
        })
    }

    /// Package path of image record `recordIndex` (1-based from the first image record).
    private mutating func image(recordIndex: Int) -> String? {
        guard (0..<database.count).contains(firstImageIndex),
              (1...(database.count - firstImageIndex)).contains(recordIndex) else { return nil }
        let index = firstImageIndex + recordIndex - 1
        let key = "rec\(index)"
        let database = self.database
        guard let size = try? database.recordSize(index) else { return nil }
        return resources.image(key: key, inputBytes: size) { try? database.record(index) }
    }

    // MARK: MOBI 6

    private func parts(_ text: [UInt8], isKF8: Bool) throws -> ([UInt8], [Range<Int>]) {
        if isKF8 { return kf8Parts(text) }
        let anchored = Self.insertingFileposAnchors(text)
        var ranges = Self.pageBreakRanges(anchored)
        guard limits.maxChapters > 0 else { throw ConvertedBookError.limitExceeded("장 수") }
        if ranges.count > limits.maxChapters {
            let group = (ranges.count + limits.maxChapters - 1) / limits.maxChapters
            ranges = stride(from: 0, to: ranges.count, by: group).map { start in
                ranges[start].lowerBound..<ranges[min(start + group, ranges.count) - 1].upperBound
            }
        }
        return (anchored, ranges)
    }

    /// Inserts `<a id="fileposN"></a>` at every offset a `filepos` link targets (moved before a
    /// tag the offset falls inside), so links survive the split into chapters.
    static func insertingFileposAnchors(_ text: [UInt8]) -> [UInt8] {
        let key = Array("filepos=".utf8)
        var targets = Set<Int>()
        var index = 0
        while index + key.count < text.count {
            if text[index] == key[0] || text[index] == key[0] - 0x20, matchesCaseInsensitive(key, in: text, at: index) {
                var cursor = index + key.count
                while cursor < text.count, text[cursor] == 0x22 || text[cursor] == 0x27 { cursor += 1 }
                var value = 0, digits = 0
                while cursor < text.count, (0x30...0x39).contains(text[cursor]), digits < 10 {
                    value = value * 10 + Int(text[cursor] - 0x30)
                    cursor += 1
                    digits += 1
                }
                if digits > 0, value < text.count { targets.insert(value) }
                index = cursor
            } else {
                index += 1
            }
        }
        guard !targets.isEmpty else { return text }
        var insertions: [(position: Int, id: Int)] = []
        for target in targets {
            var position = target
            // Inside a tag: the anchor goes before it. Tags are short, so the look-back is bounded.
            var scan = target - 1
            while scan >= max(0, target - 4_096), text[scan] != UInt8(ascii: ">") {
                if text[scan] == UInt8(ascii: "<") { position = scan; break }
                scan -= 1
            }
            insertions.append((position, target))
        }
        insertions.sort { $0.position < $1.position }
        var output: [UInt8] = []
        output.reserveCapacity(text.count + insertions.count * 32)
        var cursor = 0
        for insertion in insertions {
            output += text[cursor..<insertion.position]
            output += Array("<a id=\"filepos\(insertion.id)\"></a>".utf8)
            cursor = insertion.position
        }
        output += text[cursor...]
        return output
    }

    /// Byte ranges between `<mbp:pagebreak …>` tags (the tags themselves excluded).
    static func pageBreakRanges(_ text: [UInt8]) -> [Range<Int>] {
        let key = Array("<mbp:pagebreak".utf8)
        var ranges: [Range<Int>] = []
        var start = 0
        var index = 0
        while index + key.count <= text.count {
            if text[index] == UInt8(ascii: "<"), matchesCaseInsensitive(key, in: text, at: index) {
                ranges.append(start..<index)
                var end = index + key.count
                while end < text.count, text[end] != UInt8(ascii: ">") { end += 1 }
                start = min(end + 1, text.count)
                index = start
            } else {
                index += 1
            }
        }
        ranges.append(start..<text.count)
        return ranges
    }

    private static func matchesCaseInsensitive(_ key: [UInt8], in text: [UInt8], at index: Int) -> Bool {
        guard index + key.count <= text.count else { return false }
        for offset in 0..<key.count {
            var byte = text[index + offset]
            if (0x41...0x5A).contains(byte) { byte += 0x20 }
            if byte != key[offset] { return false }
        }
        return true
    }

    // MARK: KF8

    private func kf8Parts(_ text: [UInt8]) -> ([UInt8], [Range<Int>]) {
        var flow = text[...]
        let fdst = Int(header.uint32(at: 0xC0))
        if fdst > 0, fdst < database.count, let record = try? database.record(fdst),
           record.prefix(4) == Data("FDST".utf8), record.uint32(at: 8) > 0 {
            let start = Int(record.uint32(at: 12)), end = Int(record.uint32(at: 16))
            if start <= end, end <= text.count { flow = text[start..<end] }
        }
        // Each HTML file of the book starts with its skeleton's `<html` tag.
        let bytes = Array(flow)
        var starts: [Int] = []
        let key = Array("<html".utf8)
        var index = 0
        while index + key.count <= bytes.count {
            if bytes[index] == UInt8(ascii: "<"), Self.matchesCaseInsensitive(key, in: bytes, at: index) {
                starts.append(index)
                index += key.count
            } else {
                index += 1
            }
        }
        if starts.first != 0 { starts.insert(0, at: 0) }
        return (bytes, starts.enumerated().map { offset, start in
            start..<(offset + 1 < starts.count ? starts[offset + 1] : bytes.count)
        })
    }

    /// Base-32 (0-9, A-V) record number in `kindle:embed:XXXX`.
    static func kindleEmbedIndex(_ src: String) -> Int? {
        let prefix = "kindle:embed:"
        guard src.lowercased().hasPrefix(prefix) else { return nil }
        let digits = src.dropFirst(prefix.count).prefix { $0.isLetter || $0.isNumber }
        guard !digits.isEmpty, digits.count <= 6 else { return nil }
        return Int(digits, radix: 32)
    }

    // MARK: Chapters

    private func parse(_ markup: Data) throws -> [MarkupElement.Node] {
        do {
            return ConvertedHTMLSerializer.contentNodes(
                try limits.parseMarkup(markup, html: true)
            )
        } catch is MarkupElement.BudgetExceeded {
            throw ConvertedBookError.limitExceeded("문서 구성 요소 수")
        }
    }

    /// Chapters from parsed parts: long parts are split between top-level blocks, parts without
    /// content are carried into the next one (their anchors still resolve), and links are
    /// resolved through the ids each chapter ends up holding.
    private struct ChapterGroups {
        var groups: [[MarkupElement.Node]] = []
        var carried: [MarkupElement.Node] = []

        mutating func append(_ part: [MarkupElement.Node]) throws {
            var current = carried
            carried = []
            var size = 0
            for node in part {
                try Task.checkCancellation()
                let bytes = ConvertedHTMLSerializer.approximateBytes(node)
                if size + bytes > 512 * 1_024, ConvertedHTMLSerializer.hasContent(current) {
                    groups.append(current)
                    current = []
                    size = 0
                }
                current.append(node)
                size += bytes
            }
            if ConvertedHTMLSerializer.hasContent(current) { groups.append(current) } else { carried = current }
        }

        mutating func finish(limit: Int) throws -> [[MarkupElement.Node]] {
            guard !groups.isEmpty else { throw ConvertedBookError.empty }
            guard groups.count <= limit else { throw ConvertedBookError.limitExceeded("장 수") }
            if !carried.isEmpty { groups[groups.count - 1] += carried }
            return groups
        }
    }

    private mutating func chapter(
        _ group: [MarkupElement.Node], index: Int, resolvesFilepos: Bool, chapterByID: [String: Int], textOnly: Bool = false
    ) throws -> ConvertedBook.Chapter {
        try Task.checkCancellation()
        var collected: [String: String] = [:]
        if !textOnly { collectImages(group, into: &collected) }
        let images = collected
        let serializer = ConvertedHTMLSerializer(
            image: { element in
                if let recindex = element.attribute("recindex") { return images["r" + recindex] }
                return element.attribute("src").flatMap { images["s" + $0] }
            },
            link: { element in
                if resolvesFilepos,
                   let target = element.attribute("filepos").flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }),
                   let chapter = chapterByID["filepos\(target)"] {
                    return ConvertedBook.chapterHref(chapter, fragment: "filepos\(target)")
                }
                guard let href = element.attribute("href")?.trimmingCharacters(in: .whitespaces) else { return nil }
                if href.hasPrefix("#"), let chapter = chapterByID[String(href.dropFirst())] {
                    return ConvertedBook.chapterHref(chapter, fragment: String(href.dropFirst()))
                }
                let lower = href.lowercased()
                return lower.hasPrefix("http://") || lower.hasPrefix("https://") ? href : nil
            },
            maxDepth: limits.maxDepth
        )
        let title = ConvertedHTMLSerializer.firstHeading(in: group)
            ?? XHTMLText.shortTitle(group.map { node -> String in
                if case let .element(element) = node { return element.textContent(limit: 256) }
                if case let .text(text) = node { return text }
                return ""
            }.joined(separator: " "), limit: 40)
        return ConvertedBook.Chapter(title: title.isEmpty ? "\(index + 1)장" : title, body: serializer.serialize(group))
    }

    /// Resolves the image records the nodes reference (`recindex` or `kindle:embed`) up front, so
    /// the serializer's lookups need no mutation.
    private mutating func collectImages(_ nodes: [MarkupElement.Node], into images: inout [String: String], depth: Int = 0) {
        guard depth < limits.maxDepth else { return }
        for case let .element(element) in nodes {
            if element.localName == "img" {
                if let recindex = element.attribute("recindex"), let number = Int(recindex.trimmingCharacters(in: .whitespaces)),
                   let path = image(recordIndex: number) {
                    images["r" + recindex] = ConvertedBook.resourceHref(path)
                } else if let src = element.attribute("src"), let number = Self.kindleEmbedIndex(src),
                          let path = image(recordIndex: number) {
                    images["s" + src] = ConvertedBook.resourceHref(path)
                }
            }
            collectImages(element.children, into: &images, depth: depth + 1)
        }
    }
}
