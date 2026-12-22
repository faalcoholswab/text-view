import Foundation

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
        let title = paragraphs.first.map { XHTMLText.shortTitle($0, limit: 40) } ?? "챕터 \(index + 1)"
        return ConvertedBook.Chapter(title: title, body: paragraphs.map { "<p>" + XHTMLText.escape($0) + "</p>\n" }.joined())
    }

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

    static func trailingEntriesSize(_ record: [UInt8], flags: UInt16) -> Int {
        var size = 0
        var bits = flags >> 1
        while bits != 0 {
            if bits & 1 != 0 {
                // MOBI trailing-entry sizes are backward-encoded variable-width integers.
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

public enum PalmDOCLZ77 {
    public enum Error: Swift.Error, Equatable { case corrupted }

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
                // LZ77 copies can overlap the bytes being produced.
                var source = output.count - distance
                for _ in 0..<length where output.count < limit {
                    output.append(output[source])
                    source += 1
                }
            }
        }
    }

    public static func decompress(_ input: [UInt8], limit: Int = 1 << 26) throws -> [UInt8] {
        var output: [UInt8] = []
        try decompress(input, into: &output, limit: limit)
        return output
    }
}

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
            // MOBI header offsets are relative to the PalmDOC record, not the MOBI magic.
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
        var plan = ChapterGroups(limits: limits)
        for range in ranges {
            try Task.checkCancellation()
            try plan.append(Data(decode(Array(bytes[range])).utf8))
        }
        let groups = try plan.finish()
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
        var plan = ChapterGroups(limits: limits)
        var pending = ranges[...]
        var index = 0
        var converter = self
        var failure: Error?
        return ConvertedChapterSource(next: {
            if let failure { throw failure }
            while plan.groups.isEmpty {
                guard let range = pending.first else { return nil }
                try await checkpoint()
                do {
                    try plan.append(Data(decode(Array(bytes[range])).utf8))
                } catch {
                    failure = error
                    throw error
                }
                pending.removeFirst()
            }
            defer { index += 1 }
            let group = plan.groups.removeFirst()
            return try converter.chapter(group, index: index, resolvesFilepos: false, chapterByID: [:], textOnly: true)
        })
    }

    private mutating func image(recordIndex: Int) -> String? {
        guard (0..<database.count).contains(firstImageIndex),
              (1...(database.count - firstImageIndex)).contains(recordIndex) else { return nil }
        let index = firstImageIndex + recordIndex - 1
        let key = "rec\(index)"
        let database = self.database
        guard let size = try? database.recordSize(index) else { return nil }
        return resources.image(key: key, inputBytes: size) { try? database.record(index) }
    }

    private func parts(_ text: [UInt8], isKF8: Bool) throws -> ([UInt8], [Range<Int>]) {
        guard limits.maxChapters > 0 else { throw ConvertedBookError.limitExceeded("장 수") }
        let bytes = try isKF8 ? kf8Flow(text) : insertingFileposAnchors(text)
        var ranges: [Range<Int>] = []
        var count = 0
        try Self.forEachPart(in: bytes, isKF8: isKF8) { range in
            count += 1
            if count <= limits.maxChapters { ranges.append(range) }
        }
        if count > limits.maxChapters {
            let groupSize = (count - 1) / limits.maxChapters + 1
            ranges.removeAll(keepingCapacity: true)
            var start = 0, index = 0
            try Self.forEachPart(in: bytes, isKF8: isKF8) { range in
                if index.isMultiple(of: groupSize) { start = range.lowerBound }
                index += 1
                if index.isMultiple(of: groupSize) || index == count {
                    ranges.append(start..<range.upperBound)
                }
            }
        }
        return (bytes, ranges)
    }

    private func insertingFileposAnchors(_ text: [UInt8]) throws -> [UInt8] {
        guard text.count <= limits.maxTextBytes else { throw ConvertedBookError.limitExceeded("본문 크기") }
        let key = Array("filepos=".utf8)
        let prefix = "<a id=\"filepos", suffix = "\"></a>"
        let anchorOverhead = prefix.utf8.count + suffix.utf8.count
        var targets = Set<Int>()
        var outputSize = text.count
        var index = 0, nextCheckpoint = 0
        while index + key.count < text.count {
            if index >= nextCheckpoint {
                try Task.checkCancellation()
                nextCheckpoint = index + 4_096
            }
            guard text[index] == key[0] || text[index] == key[0] - 0x20,
                  Self.matchesCaseInsensitive(key, in: text, at: index) else {
                index += 1
                continue
            }
            index += key.count
            while index < text.count, text[index] == 0x22 || text[index] == 0x27 {
                if index.isMultiple(of: 4_096) { try Task.checkCancellation() }
                index += 1
            }
            var value = 0, digits = 0
            while digits < 10, index < text.count, (0x30...0x39).contains(text[index]) {
                value = value * 10 + Int(text[index] - 0x30)
                index += 1
                digits += 1
            }
            if digits > 0, value < text.count, targets.insert(value).inserted {
                guard targets.count <= limits.maxNodes else { throw ConvertedBookError.limitExceeded("문서 구성 요소 수") }
                let bytes = anchorOverhead + String(value).utf8.count
                guard bytes <= limits.maxTextBytes - outputSize else {
                    throw ConvertedBookError.limitExceeded("본문 크기")
                }
                outputSize += bytes
            }
        }
        guard !targets.isEmpty else { return text }
        var output: [UInt8] = []
        output.reserveCapacity(outputSize)
        var cursor = 0, lastOpen = -1, lastClose = -1
        for index in text.indices {
            if index.isMultiple(of: 4_096) { try Task.checkCancellation() }
            if targets.remove(index) != nil {
                let position = lastOpen > lastClose && index - lastOpen <= 4_096 ? lastOpen : index
                output.append(contentsOf: text[cursor..<position])
                output.append(contentsOf: "\(prefix)\(index)\(suffix)".utf8)
                cursor = position
                if targets.isEmpty { break }
            }
            switch text[index] {
            case UInt8(ascii: "<"): lastOpen = index
            case UInt8(ascii: ">"): lastClose = index
            default: break
            }
        }
        output.append(contentsOf: text[cursor...])
        return output
    }

    private static func forEachPart(in text: [UInt8], isKF8: Bool, _ visit: (Range<Int>) -> Void) throws {
        let key = Array((isKF8 ? "<html" : "<mbp:pagebreak").utf8)
        var start = 0, index = 0, nextCheckpoint = 0
        while index + key.count <= text.count {
            if index >= nextCheckpoint {
                try Task.checkCancellation()
                nextCheckpoint = index + 4_096
            }
            guard text[index] == UInt8(ascii: "<"), matchesCaseInsensitive(key, in: text, at: index) else {
                index += 1
                continue
            }
            if isKF8 {
                if index > start { visit(start..<index) }
                start = index
                index += key.count
            } else {
                visit(start..<index)
                index += key.count
                while index < text.count, text[index] != UInt8(ascii: ">") {
                    if index.isMultiple(of: 4_096) { try Task.checkCancellation() }
                    index += 1
                }
                start = min(index + 1, text.count)
                index = start
            }
        }
        visit(start..<text.count)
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

    private func kf8Flow(_ text: [UInt8]) -> [UInt8] {
        let fdst = Int(header.uint32(at: 0xC0))
        if fdst > 0, fdst < database.count, let record = try? database.record(fdst),
           record.prefix(4) == Data("FDST".utf8), record.uint32(at: 8) > 0 {
            let start = Int(record.uint32(at: 12)), end = Int(record.uint32(at: 16))
            if start <= end, end <= text.count { return Array(text[start..<end]) }
        }
        return text
    }

    static func kindleEmbedIndex(_ src: String) -> Int? {
        let prefix = "kindle:embed:"
        guard src.lowercased().hasPrefix(prefix) else { return nil }
        let digits = src.dropFirst(prefix.count).prefix { $0.isLetter || $0.isNumber }
        guard !digits.isEmpty, digits.count <= 6 else { return nil }
        return Int(digits, radix: 32)
    }

    private struct ChapterGroups {
        var groups: [[MarkupElement.Node]] = []
        private var carriedWithoutContent: [MarkupElement.Node] = []
        private let limits: ConvertedBookLimits
        private var budget: MarkupElement.Budget
        private var chapterCount = 0

        init(limits: ConvertedBookLimits) {
            self.limits = limits
            budget = limits.markupBudget
        }

        mutating func append(_ markup: Data) throws {
            let part = try parse(markup)
            var current = carriedWithoutContent
            carriedWithoutContent = []
            var size = 0
            var currentHasContent = false
            for node in part {
                try Task.checkCancellation()
                let bytes = ConvertedHTMLSerializer.approximateBytes(node)
                if size + bytes > 512 * 1_024, currentHasContent {
                    try appendGroup(current)
                    current = []
                    size = 0
                    currentHasContent = false
                }
                current.append(node)
                size += bytes
                if !currentHasContent, ConvertedHTMLSerializer.hasContent([node]) { currentHasContent = true }
            }
            if currentHasContent {
                try appendGroup(current)
            } else {
                carriedWithoutContent = current
            }
        }

        private mutating func appendGroup(_ group: [MarkupElement.Node]) throws {
            guard chapterCount < limits.maxChapters else { throw ConvertedBookError.limitExceeded("장 수") }
            groups.append(group)
            chapterCount += 1
        }

        private mutating func parse(_ markup: Data) throws -> [MarkupElement.Node] {
            do {
                let document = try MarkupElement.parse(markup, html: true, budget: budget)
                var remaining = budget
                try consumeMarkupBudget(document, depth: 0, remaining: &remaining)
                budget = remaining
                return ConvertedHTMLSerializer.contentNodes(document)
            } catch is MarkupElement.BudgetExceeded {
                throw ConvertedBookError.limitExceeded("문서 구성 요소 수")
            }
        }

        private func consumeMarkupBudget(
            _ element: MarkupElement, depth: Int, remaining: inout MarkupElement.Budget
        ) throws {
            guard depth <= limits.maxDepth else { throw MarkupElement.BudgetExceeded() }
            for child in element.children {
                if remaining.maxNodes.isMultiple(of: 4_096) { try Task.checkCancellation() }
                remaining.maxNodes -= 1
                switch child {
                case let .element(element):
                    guard element.attributes.count <= remaining.maxAttributes else { throw MarkupElement.BudgetExceeded() }
                    remaining.maxAttributes -= element.attributes.count
                    try consumeMarkupBudget(element, depth: depth + 1, remaining: &remaining)
                case let .text(text):
                    remaining.maxTextBytes -= text.utf8.count
                }
            }
        }

        mutating func finish() throws -> [[MarkupElement.Node]] {
            guard !groups.isEmpty else { throw ConvertedBookError.empty }
            if !carriedWithoutContent.isEmpty { groups[groups.count - 1] += carriedWithoutContent }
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
        return ConvertedBook.Chapter(title: title.isEmpty ? "챕터 \(index + 1)" : title, body: serializer.serialize(group))
    }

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
