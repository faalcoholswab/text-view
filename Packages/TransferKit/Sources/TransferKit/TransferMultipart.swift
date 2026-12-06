import Foundation

struct MultipartFailure: Error {
    let status: Int
    let message: String

    init(_ status: Int, _ message: String) {
        self.status = status
        self.message = message
    }
}

struct MultipartPartSink {
    let limit: UInt64
    let limitMessage: String
    let file: FileHandle?
    private(set) var byteCount: UInt64 = 0

    init(limit: UInt64, limitMessage: String, file: FileHandle?) {
        self.limit = limit
        self.limitMessage = limitMessage
        self.file = file
    }

    mutating func consume(_ bytes: ArraySlice<UInt8>) throws {
        guard !bytes.isEmpty else { return }
        let (next, overflow) = byteCount.addingReportingOverflow(UInt64(bytes.count))
        if overflow || next > limit {
            throw MultipartFailure(413, limitMessage)
        }
        if let file {
            try bytes.withUnsafeBytes { try file.write(contentsOf: $0) }
        }
        byteCount = next
    }
}

struct MultipartUploadTarget {
    let directory: URL
    private(set) var hasSeenFilePart = false
    private var handle: FileHandle?
    private var fileURL: URL?
    private var fileName: String?
    private var byteCount: UInt64 = 0
    private var needsCleanup = false

    init(directory: URL) {
        self.directory = directory
    }

    var uploadedFile: TransferUploadedFile? {
        guard hasSeenFilePart, let fileURL, let fileName, byteCount > 0 else { return nil }
        return TransferUploadedFile(fileURL: fileURL, originalFileName: fileName, byteCount: byteCount)
    }

    mutating func markFilePart() {
        hasSeenFilePart = true
    }

    mutating func createFile(named name: String) throws -> FileHandle {
        needsCleanup = true
        let url = directory.appendingPathComponent(name, isDirectory: false)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw MultipartFailure(500, "임시 파일을 만들지 못했습니다.")
        }
        let opened = try FileHandle(forWritingTo: url)
        handle = opened
        fileURL = url
        fileName = name
        return opened
    }

    mutating func finishFile(byteCount: UInt64) throws {
        try handle?.close()
        handle = nil
        self.byteCount = byteCount
        if byteCount == 0 {
            throw MultipartFailure(400, "빈 파일은 업로드할 수 없습니다.")
        }
    }

    mutating func discard() {
        try? handle?.close()
        handle = nil
        if needsCleanup {
            try? FileManager.default.removeItem(at: directory)
            needsCleanup = false
        }
    }
}

struct MultipartScanner<Connection: TransferConnection> {
    private enum DelimiterSuffix {
        case partStart, close, other
    }

    private static var cr: UInt8 { 0x0D }
    private static var lf: UInt8 { 0x0A }
    private static var dash: UInt8 { 0x2D }

    private var reader: BodyReader<Connection>
    private var bytes: [UInt8] = []
    private var start = 0
    private let dashBoundary: [UInt8]
    private let delimiter: [UInt8]

    init(reader: BodyReader<Connection>, boundary: String) {
        self.reader = reader
        dashBoundary = Array("--\(boundary)".utf8)
        delimiter = Array("\r\n--\(boundary)".utf8)
    }

    private var count: Int { bytes.count - start }
    private var window: ArraySlice<UInt8> { bytes[start...] }

    private subscript(offset: Int) -> UInt8 { bytes[start + offset] }

    private func prefix(_ length: Int) -> ArraySlice<UInt8> {
        bytes[start..<(start + length)]
    }

    private mutating func discard(_ length: Int) {
        start += length
    }

    private mutating func discardAll() {
        bytes.removeAll(keepingCapacity: true)
        start = 0
    }

    private mutating func pullMore() async throws -> Bool {
        while true {
            if Task.isCancelled { throw BodyReadError.cancelled }
            guard let chunk = try await reader.nextChunk() else {
                return false
            }
            if !chunk.isEmpty {
                if start > 0 {
                    bytes.removeSubrange(..<start)
                    start = 0
                }
                bytes.append(contentsOf: chunk)
                return true
            }
        }
    }

    private mutating func ensure(_ length: Int) async throws -> Bool {
        while count < length {
            guard try await pullMore() else { return false }
        }
        return true
    }

    private func firstIndex(of byte: UInt8) -> Int? {
        bytes.withUnsafeBytes { raw in
            guard count > 0, let base = raw.baseAddress,
                  let hit = memchr(base + start, Int32(byte), count) else { return nil }
            return (base + start).distance(to: UnsafeRawPointer(hit))
        }
    }

    private func firstIndexOfDelimiter() -> Int? {
        let length = delimiter.count
        return bytes.withUnsafeBytes { raw in
            delimiter.withUnsafeBytes { pattern in
                guard count >= length, let base = raw.baseAddress, let needle = pattern.baseAddress else { return nil }
                let origin = base + start
                let last = count - length
                var position = 0
                while position <= last {
                    guard let hit = memchr(origin + position, Int32(Self.cr), last - position + 1) else { return nil }
                    let index = origin.distance(to: UnsafeRawPointer(hit))
                    if memcmp(origin + index, needle, length) == 0 { return index }
                    position = index + 1
                }
                return nil
            }
        }
    }

    private func delimiterSuffix(at offset: Int) -> DelimiterSuffix {
        switch (self[offset], self[offset + 1]) {
        case (Self.cr, Self.lf): return .partStart
        case (Self.dash, Self.dash): return .close
        default: return .other
        }
    }

    mutating func skipPreamble(limit: Int) async throws {
        if try await consumeLeadingBoundary() { return }
        var budget = limit
        while true {
            guard let index = firstIndexOfDelimiter() else {
                let tail = window.suffix(delimiter.count - 1)
                let partialStart = tail.lastIndex(of: Self.cr).flatMap { index in
                    delimiter.starts(with: bytes[index...]) ? index - start : nil
                } ?? count
                try discardPreamble(partialStart, budget: &budget, message: "멀티파트 시작 경계를 찾지 못했습니다.")
                guard try await pullMore() else {
                    throw MultipartFailure(400, "멀티파트 경계를 찾지 못했습니다.")
                }
                continue
            }
            try discardPreamble(index, budget: &budget, message: "멀티파트 형식이 올바르지 않습니다.")
            guard try await ensure(delimiter.count + 2) else {
                throw MultipartFailure(400, "멀티파트 본문이 완전하지 않습니다.")
            }
            switch delimiterSuffix(at: delimiter.count) {
            case .partStart:
                discard(delimiter.count + 2)
                return
            case .close:
                throw MultipartFailure(400, "업로드할 파일이 없습니다.")
            case .other:
                try discardPreamble(delimiter.count, budget: &budget, message: "멀티파트 형식이 올바르지 않습니다.")
            }
        }
    }

    private mutating func consumeLeadingBoundary() async throws -> Bool {
        while count < dashBoundary.count && dashBoundary.starts(with: window) {
            guard try await pullMore() else { break }
        }
        guard window.starts(with: dashBoundary) else { return false }
        _ = try await ensure(dashBoundary.count + 2)
        let suffix = window.dropFirst(dashBoundary.count).prefix(2)
        if suffix.elementsEqual([Self.cr, Self.lf]) {
            discard(dashBoundary.count + 2)
            return true
        }
        if suffix.elementsEqual([Self.dash, Self.dash]) {
            throw MultipartFailure(400, "업로드할 파일이 없습니다.")
        }
        return false
    }

    private mutating func discardPreamble(_ length: Int, budget: inout Int, message: String) throws {
        guard length <= budget else { throw MultipartFailure(400, message) }
        budget -= length
        discard(length)
    }

    mutating func readPartHeaders(maxBytes: Int, maxCount: Int) async throws -> [TransferHTTPHeader] {
        var headers: [TransferHTTPHeader] = []
        var headerBytes = 0
        while true {
            guard let lfIndex = firstIndex(of: Self.lf) else {
                if headerBytes + count > maxBytes {
                    throw MultipartFailure(431, "멀티파트 헤더가 너무 큽니다.")
                }
                guard try await pullMore() else {
                    throw MultipartFailure(400, "멀티파트 헤더가 완전하지 않습니다.")
                }
                continue
            }
            headerBytes += lfIndex + 1
            if headerBytes > maxBytes {
                throw MultipartFailure(431, "멀티파트 헤더가 너무 큽니다.")
            }
            guard lfIndex > 0, self[lfIndex - 1] == Self.cr else {
                throw MultipartFailure(400, "멀티파트 헤더 형식이 올바르지 않습니다.")
            }
            let line = Array(prefix(lfIndex - 1))
            discard(lfIndex + 1)
            if line.isEmpty { return headers }
            if headers.count >= maxCount {
                throw MultipartFailure(431, "멀티파트 헤더 개수가 너무 많습니다.")
            }
            guard let header = Self.parseHeaderLine(line) else {
                throw MultipartFailure(400, "멀티파트 헤더가 올바르지 않습니다.")
            }
            headers.append(header)
        }
    }

    mutating func scanPartBody(into sink: inout MultipartPartSink) async throws -> Bool {
        let tailKeep = max(0, delimiter.count - 1)
        while true {
            guard let index = firstIndexOfDelimiter() else {
                if count > tailKeep {
                    let safeCount = count - tailKeep
                    try sink.consume(prefix(safeCount))
                    discard(safeCount)
                }
                guard try await pullMore() else {
                    throw MultipartFailure(400, "멀티파트 종료 경계가 누락되었습니다.")
                }
                continue
            }
            try sink.consume(prefix(index))
            discard(index)
            guard try await ensure(delimiter.count + 2) else {
                throw MultipartFailure(400, "멀티파트 종료 경계가 누락되었습니다.")
            }
            switch delimiterSuffix(at: delimiter.count) {
            case .partStart:
                discard(delimiter.count + 2)
                return false
            case .close:
                discard(delimiter.count + 2)
                return true
            case .other:
                try sink.consume(prefix(delimiter.count))
                discard(delimiter.count)
            }
        }
    }

    // Drop padding as it arrives so even a long delimiter line stays bounded.
    mutating func finishClosingDelimiter() async throws -> Bool {
        while true {
            if let first = window.firstIndex(where: { $0 != 0x20 && $0 != 0x09 }) {
                guard bytes[first] == Self.cr else { return false }
                discard(first - start)
                if count == 1 {
                    guard try await pullMore() else { return false }
                }
                guard self[1] == Self.lf else { return false }

                discardAll()
                while try await reader.nextChunk() != nil {}
                return true
            }
            discardAll()
            guard try await pullMore() else { return true }
        }
    }

    private static func parseHeaderLine(_ bytes: [UInt8]) -> TransferHTTPHeader? {
        guard let first = bytes.first, first != 0x20 && first != 0x09 else { return nil }
        guard let colon = bytes.firstIndex(of: 0x3A) else { return nil }
        let nameBytes = bytes[..<colon]
        guard !nameBytes.isEmpty else { return nil }

        var start = colon + 1
        var end = bytes.count
        while start < end && (bytes[start] == 0x20 || bytes[start] == 0x09) { start += 1 }
        while end > start && (bytes[end - 1] == 0x20 || bytes[end - 1] == 0x09) { end -= 1 }
        let valueBytes = bytes[start..<end]
        for b in valueBytes {
            if !((b == 0x09) || (b >= 0x20 && b != 0x7F)) {
                return nil
            }
        }
        return TransferHTTPHeader(
            name: String(decoding: nameBytes, as: UTF8.self),
            value: String(decoding: valueBytes, as: UTF8.self)
        )
    }
}
