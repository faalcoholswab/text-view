import CZlib

struct ZipRecord: Sendable {
    static let localHeaderLength = 30

    let entry: ArchiveEntry
    let name: [UInt8]
    let flags: UInt16
    let method: UInt16
    let crc: UInt32
    let compressed: UInt64
    let uncompressed: UInt64
    let localOffset: UInt64
    let usesZip64Sizes: Bool
    var hasZip64Extra = false
    var usesUnicodeOverride = false
    var nextLocalOffset: UInt64? = nil
    var overlapsEarlierMember = false
}

struct ZipDirectory {
    static let endRecordLength = 22

    let start: UInt64
    let entries: [ArchiveEntry]
    let records: [ArchiveEntry.ID: ZipRecord]

    init(input: ZipInput, limits: ArchiveOpenLimits) throws {
        self = try Self.locate(in: input, limits: limits)
    }

    private init(input: ZipInput, location: Location, limits: ArchiveOpenLimits) throws {
        var collector = EntryCollector(limits: limits)
        var reader = CentralReader(input: input, location: location)
        while reader.remaining > 0 {
            try Task.checkCancellation()
            guard let header = try CentralHeader(reader: &reader) else { break }
            if reader.rejection == nil {
                do {
                    try collector.add(header)
                } catch let error as ArchiveOpenError {
                    reader.reject(error)
                }
            }
            reader.skip(header.commentCount)
        }
        try Task.checkCancellation()
        if let rejection = reader.rejection { throw rejection.error }
        guard collector.security.entryCount == location.count else { throw ArchiveOpenError.corruptedArchive }
        try collector.rejectFilesUsedAsDirectories()
        try collector.linkLocalMembers()
        try Task.checkCancellation()
        start = location.start
        entries = collector.entries
        records = collector.records
    }

    private struct InvalidDirectoryStructure: Error {}

    private struct Rejection {
        // A false directory contained in an EOCD comment fits within this budget.
        private static let byteBudget = Int(UInt16.max)

        let error: ArchiveOpenError
        private var inspectionBytes: Int
        private var fetchBytes: Int

        init(error: ArchiveOpenError, prefetched: Int) {
            self.error = error
            inspectionBytes = Self.byteBudget
            fetchBytes = Self.byteBudget - prefetched
        }

        mutating func chargeInspection(_ count: Int) throws {
            inspectionBytes = try spend(count, from: inspectionBytes)
        }

        mutating func chargeFetch(_ count: Int) throws {
            fetchBytes = try spend(count, from: fetchBytes)
        }

        private func spend(_ count: Int, from remaining: Int) throws -> Int {
            guard count <= remaining else {
                try Task.checkCancellation()
                throw error
            }
            return remaining - count
        }
    }

    private struct CentralReader {
        private static let windowSize = 64 * 1_024

        private let input: ZipInput
        private let end: UInt64
        private var offset: UInt64
        private var windowStart: UInt64
        private var window: [UInt8] = []
        private var preferCompactRefill = false
        private(set) var rejection: Rejection?

        init(input: ZipInput, location: Location) {
            self.input = input
            end = location.end
            offset = location.start
            windowStart = location.start
        }

        var remaining: UInt64 { end - offset }
        private var windowEnd: UInt64 { windowStart + UInt64(window.count) }

        mutating func reject(_ error: ArchiveOpenError) {
            // Speculative bytes beyond the rejected record's fields spend the follow-up I/O budget.
            let prefetched = windowEnd > offset ? Int(windowEnd - offset) : 0
            rejection = Rejection(error: error, prefetched: prefetched)
        }

        mutating func skip(_ count: UInt64) {
            offset += count
            if count > 0, offset > windowEnd { preferCompactRefill = true }
        }

        mutating func read(_ count: Int) throws -> ArraySlice<UInt8> {
            guard UInt64(count) <= remaining else { throw InvalidDirectoryStructure() }
            try rejection?.chargeInspection(count)
            guard count > 0 else { return [] }
            if offset >= windowEnd { try refill(needed: count) }
            let first = take(min(count, Int(windowEnd - offset)))
            guard first.count < count else { return first }

            var bytes: [UInt8] = []
            bytes.reserveCapacity(count)
            bytes.append(contentsOf: first)
            while bytes.count < count {
                let needed = count - bytes.count
                try refill(needed: needed)
                bytes.append(contentsOf: take(min(needed, window.count)))
            }
            return bytes[...]
        }

        private mutating func refill(needed: Int) throws {
            let stride = rejection == nil && !preferCompactRefill ? Self.windowSize : min(needed, Self.windowSize)
            preferCompactRefill = false
            let count = Int(min(UInt64(stride), remaining))
            try rejection?.chargeFetch(count)
            window = try input.readBytes(at: offset, count: count, before: end)
            windowStart = offset
        }

        private mutating func take(_ count: Int) -> ArraySlice<UInt8> {
            let start = Int(offset - windowStart)
            offset += UInt64(count)
            return window[start..<(start + count)]
        }
    }

    private struct CentralHeader {
        private static let length = 46

        let commentCount: UInt64
        let name: ArraySlice<UInt8>
        let extra: ZipExtraFields
        let flags: UInt16
        let method: UInt16
        let crc: UInt32
        let host: UInt8
        let attributes: UInt32
        let compressed: UInt64
        let uncompressed: UInt64
        let localOffset: UInt64
        let disk: UInt32
        let usesZip64Sizes: Bool

        init?(reader: inout CentralReader) throws {
            let remaining = reader.remaining
            guard remaining >= 6 else { throw InvalidDirectoryStructure() }
            let fixedCount = Int(min(UInt64(Self.length), remaining))
            let header = try reader.read(fixedCount)
            let signature = header.zipUInt32(at: 0)
            if signature == 0x05054b50 {
                guard UInt64(header.zipUInt16(at: 4)) == remaining - 6 else { throw InvalidDirectoryStructure() }
                return nil
            }
            guard header.count == Self.length, signature == 0x02014b50 else { throw InvalidDirectoryStructure() }
            let nameCount = Int(header.zipUInt16(at: 28))
            let extraCount = Int(header.zipUInt16(at: 30))
            commentCount = UInt64(header.zipUInt16(at: 32))
            let variableCount = nameCount + extraCount
            guard UInt64(variableCount) + commentCount <= reader.remaining else {
                throw InvalidDirectoryStructure()
            }
            let variable = try reader.read(variableCount)
            name = variable.prefix(nameCount)
            flags = header.zipUInt16(at: 8)
            method = header.zipUInt16(at: 10)
            crc = header.zipUInt32(at: 16)
            host = header[header.startIndex + 5]
            attributes = header.zipUInt32(at: 38)
            let compressed32 = header.zipUInt32(at: 20)
            let uncompressed32 = header.zipUInt32(at: 24)
            usesZip64Sizes = compressed32 == .max || uncompressed32 == .max
            do {
                extra = try ZipExtraFields(variable.dropFirst(nameCount), rejectUnsupported: false)
                var zip64 = Zip64Values(extra.zip64)
                uncompressed = try zip64.sizeOrOffset(uncompressed32)
                compressed = try zip64.sizeOrOffset(compressed32)
                localOffset = try zip64.sizeOrOffset(header.zipUInt32(at: 42))
                disk = try zip64.disk(header.zipUInt16(at: 34))
            } catch ZipFileError.shortRead {
                throw InvalidDirectoryStructure()
            }
        }

        // Local extras can differ, so the central record gives only a lower bound.
        var minimumLocalEnd: UInt64 {
            let descriptorLength = flags & 0x0008 == 0 ? 0 : (usesZip64Sizes ? 20 : 12)
            let overhead = UInt64(ZipRecord.localHeaderLength + name.count + descriptorLength)
            let overheadEnd = localOffset + min(overhead, UInt64.max - localOffset)
            return overheadEnd + min(compressed, UInt64.max - overheadEnd)
        }
    }

    private struct EntryCollector {
        let limits: ArchiveOpenLimits
        var security: ArchiveEntrySecurity
        var paths: [[String]: ZipEntryPath] = [:]
        var entries: [ArchiveEntry] = []
        var records: [ArchiveEntry.ID: ZipRecord] = [:]
        var localMembers: [(offset: UInt64, minimumEnd: UInt64, id: ArchiveEntry.ID?)] = []

        init(limits: ArchiveOpenLimits) {
            self.limits = limits
            security = ArchiveEntrySecurity(limits: limits)
        }

        mutating func add(_ header: CentralHeader) throws {
            try security.countEntry()
            try security.chargeNameBytes(UInt64(header.name.count))
            if let tag = header.extra.unsupportedTag { throw ArchiveOpenError.unsupportedEntryExtraField(tag) }
            guard header.disk == 0 else { throw ArchiveOpenError.unsupportedArchive }
            let path = try registerPath(header)
            if !path.isIgnored, path.kind == .file, (header.flags & 0x0041 != 0 || header.method == 99) {
                throw ArchiveOpenError.encryptedArchive
            }
            try security.chargeUncompressedBytes(header.uncompressed)
            guard !ArchiveEntrySecurity.ratioExceeded(header.uncompressed, header.compressed, limits: limits) else {
                throw ArchiveOpenError.compressionRatioExceeded(limit: limits.maxCompressionRatio)
            }
            let entry: ArchiveEntry? = path.isIgnored ? nil : ArchiveEntry(path: path.value, kind: path.kind)
            localMembers.append((header.localOffset, header.minimumLocalEnd, entry?.id))
            guard let entry else { return }
            entries.append(entry)
            records[entry.id] = ZipRecord(
                entry: entry, name: Array(header.name), flags: header.flags, method: header.method, crc: header.crc,
                compressed: header.compressed, uncompressed: header.uncompressed, localOffset: header.localOffset,
                usesZip64Sizes: header.usesZip64Sizes,
                hasZip64Extra: header.extra.zip64 != nil, usesUnicodeOverride: path.usesUnicodeOverride
            )
        }

        private mutating func registerPath(_ header: CentralHeader) throws -> ZipEntryPath {
            let name = header.name
            let unicodePath = ZipEntryPath.unicodeOverride(for: name, flags: header.flags,
                                                           field: header.extra.unicodePath)
            if let unicodePath {
                try security.chargeNameBytes(UInt64(unicodePath.count))
                try ArchiveEntrySecurity.checkComponentLimit(unicodePath, limit: limits.maxPathComponents)
            }
            try ArchiveEntrySecurity.checkComponentLimit(name, limit: limits.maxPathComponents)
            let path = try ZipEntryPath(name: name, flags: header.flags, unicodePath: unicodePath,
                                        host: header.host, attributes: header.attributes)
            try claim(path.collisionKey, for: path)
            if path.needsCP437CollisionKey {
                try security.chargeNameBytes(UInt64(name.count))
                let alternate = try ZipEntryPath.cp437CollisionKey(for: name)
                if alternate != path.collisionKey { try claim(alternate, for: path) }
            }
            return path
        }

        private mutating func claim(_ key: [String], for path: ZipEntryPath) throws {
            guard paths.updateValue(path, forKey: key) == nil else { throw ArchiveOpenError.duplicatePath(path.value) }
        }

        func rejectFilesUsedAsDirectories() throws {
            let ordered = try paths.sorted { lhs, rhs in
                try Task.checkCancellation()
                return lhs.key.lexicographicallyPrecedes(rhs.key)
            }
            for (path, next) in zip(ordered, ordered.dropFirst()) {
                try Task.checkCancellation()
                if path.value.kind == .file, next.key.starts(with: path.key) {
                    throw ArchiveOpenError.duplicatePath(path.value.value)
                }
            }
        }

        mutating func linkLocalMembers() throws {
            let ordered = try localMembers.sorted { lhs, rhs in
                try Task.checkCancellation()
                return lhs.offset < rhs.offset
            }
            var earlierMinimumEnd: UInt64 = 0
            for (index, member) in ordered.enumerated() {
                try Task.checkCancellation()
                let nextLocalOffset: UInt64? = index + 1 < ordered.count ? ordered[index + 1].offset : nil
                guard nextLocalOffset != member.offset else { throw ArchiveOpenError.corruptedArchive }
                if let id = member.id {
                    records[id]?.nextLocalOffset = nextLocalOffset
                    records[id]?.overlapsEarlierMember = member.offset < earlierMinimumEnd
                }
                earlierMinimumEnd = max(earlierMinimumEnd, member.minimumEnd)
            }
        }
    }

    private struct Location {
        let start: UInt64
        let end: UInt64
        let count: UInt64

        init(start: UInt64, size: UInt64, end: UInt64, count: UInt64) throws {
            guard start <= end, size == end - start else {
                throw InvalidDirectoryStructure()
            }
            self.start = start
            self.end = end
            self.count = count
        }
    }

    private static func locate(in input: ZipInput, limits: ArchiveOpenLimits) throws -> ZipDirectory {
        let length = endRecordLength
        let end = input.byteCount
        let lowerBound = end - min(end, UInt64(length + Int(UInt16.max)))
        var start = end - min(end, UInt64(length))
        var window = try input.readBytes(at: start, count: Int(end - start), before: end)
        var preciseReads = 8
        var sawInvalidCandidate = false
        while true {
            if window.count >= length {
                for index in stride(from: window.count - length, through: 0, by: -1) where window[index] == 0x50 {
                    let offset = start + UInt64(index)
                    if window.zipUInt32(at: index) == 0x06054b50,
                       UInt64(window.zipUInt16(at: index + 20)) == end - offset - UInt64(length) {
                        do {
                            return try Self.readCandidate(in: input, eocd: offset,
                                                          record: window[index..<(index + length)], limits: limits)
                        } catch is InvalidDirectoryStructure {
                            sawInvalidCandidate = true
                        }
                    }
                }
            }
            guard start > lowerBound else { break }
            try Task.checkCancellation()
            let step: Int
            if preciseReads > 0 {
                preciseReads -= 1
                let maxStep = Int(min(start - lowerBound, UInt64(length - 1)))
                let commentLength = Int(end - start - UInt64(length))
                var candidate = 1
                while candidate < maxStep,
                      Int(window.zipUInt16(at: length - 2 - candidate)) != commentLength + candidate {
                    candidate += 1
                }
                step = candidate
            } else {
                step = Int(min(start - lowerBound, 4_096))
            }
            let next = start - UInt64(step)
            let prefix = try input.readBytes(at: next, count: step, before: start)
            window = prefix + window.prefix(length - 1)
            start = next
        }
        if sawInvalidCandidate || (start == 0 && window.count >= 4 &&
            [0x04034b50, 0x02014b50, 0x06054b50, 0x06064b50].contains(window.zipUInt32(at: 0))) {
            throw ArchiveOpenError.corruptedArchive
        }
        throw ArchiveOpenError.notZipArchive
    }

    private static func readCandidate(
        in input: ZipInput, eocd: UInt64, record: ArraySlice<UInt8>, limits: ArchiveOpenLimits
    ) throws -> ZipDirectory {
        let disk = record.zipUInt16(at: 4)
        let centralDisk = record.zipUInt16(at: 6)
        let diskCount = record.zipUInt16(at: 8)
        let count = record.zipUInt16(at: 10)
        let size = record.zipUInt32(at: 12)
        let offset = record.zipUInt32(at: 16)
        let classicFits = UInt64(offset) + UInt64(size) == eocd
        let hasSentinel = offset == .max || size == .max ||
            [disk, centralDisk, diskCount, count].contains(UInt16.max)
        if !classicFits || hasSentinel, eocd >= 20 {
            let locatorOffset = eocd - 20
            let locator = try input.read(at: locatorOffset, count: 20, before: eocd)
            if locator.zipUInt32(at: 0) == 0x07064b50 {
                do {
                    let zip64Offset = locator.zipUInt64(at: 8)
                    guard zip64Offset <= locatorOffset, locatorOffset - zip64Offset >= 56 else {
                        throw InvalidDirectoryStructure()
                    }
                    let zip64 = try input.read(at: zip64Offset, count: 56, before: locatorOffset)
                    let zip64Size = zip64.zipUInt64(at: 4)
                    guard zip64.zipUInt32(at: 0) == 0x06064b50,
                          zip64Size >= 44, zip64Size == locatorOffset - zip64Offset - 12 else {
                        throw InvalidDirectoryStructure()
                    }
                    let realDiskCount = zip64.zipUInt64(at: 24)
                    let realCount = zip64.zipUInt64(at: 32)
                    let realSize = zip64.zipUInt64(at: 40)
                    let realOffset = zip64.zipUInt64(at: 48)
                    let location = try Location(start: realOffset, size: realSize, end: zip64Offset, count: realCount)
                    guard (size == .max || UInt64(size) == realSize),
                          (offset == .max || UInt64(offset) == realOffset) else {
                        throw InvalidDirectoryStructure()
                    }
                    guard locator.zipUInt32(at: 4) == 0, locator.zipUInt32(at: 16) == 1,
                          (disk == 0 || disk == .max), (centralDisk == 0 || centralDisk == .max),
                          zip64.zipUInt32(at: 16) == 0, zip64.zipUInt32(at: 20) == 0 else {
                        throw ArchiveOpenError.unsupportedArchive
                    }
                    guard realDiskCount == realCount,
                          (diskCount == .max || UInt64(diskCount) == realDiskCount),
                          (count == .max || UInt64(count) == realCount) else {
                        throw InvalidDirectoryStructure()
                    }
                    return try ZipDirectory(input: input, location: location, limits: limits)
                } catch is InvalidDirectoryStructure where classicFits {
                    // A saturated classic field can be a literal value, not a Zip64 sentinel.
                }
            }
        }
        let location = try Location(start: UInt64(offset), size: UInt64(size), end: eocd, count: UInt64(count))
        guard disk == 0, centralDisk == 0 else { throw ArchiveOpenError.unsupportedArchive }
        guard diskCount == count else { throw InvalidDirectoryStructure() }
        return try ZipDirectory(input: input, location: location, limits: limits)
    }
}

func zipCRC32(_ initial: uLong, _ bytes: UnsafeBufferPointer<UInt8>) -> uLong {
    crc32(initial, bytes.baseAddress, uInt(bytes.count))
}
