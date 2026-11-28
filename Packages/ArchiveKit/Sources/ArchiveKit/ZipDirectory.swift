import CZlib

struct ZipRecord: Sendable {
    let entry: ArchiveEntry
    let name: [UInt8]
    let flags: UInt16
    let method: UInt16
    let crc: UInt32
    let compressed: UInt64
    let uncompressed: UInt64
    let localOffset: UInt64
    let usesZip64Sizes: Bool
}

struct ZipDirectory {
    private static let headerLength = 46

    let start: UInt64
    let entries: [ArchiveEntry]
    let records: [ArchiveEntry.ID: ZipRecord]

    init(input: ZipInput, limits: ArchiveOpenLimits) throws {
        let location = try Self.locate(in: input)
        var offset = location.start
        var security = ArchiveEntrySecurity(limits: limits)
        var paths: [[String]: ZipEntryPath] = [:]
        var entries: [ArchiveEntry] = []
        var records: [ArchiveEntry.ID: ZipRecord] = [:]

        while offset < location.end {
            try Task.checkCancellation()
            let header = try input.read(at: offset, count: Self.headerLength, before: location.end)
            guard header.zipUInt32(at: 0) == 0x02014b50 else {
                throw ArchiveOpenError.corruptedArchive
            }
            try security.countEntry()
            let nameCount = Int(header.zipUInt16(at: 28))
            try security.chargeNameBytes(UInt64(nameCount))
            let extraCount = Int(header.zipUInt16(at: 30))
            let commentCount = UInt64(header.zipUInt16(at: 32))
            let variable = try input.readBytes(at: offset + UInt64(Self.headerLength),
                                               count: nameCount + extraCount, before: location.end)
            offset += UInt64(Self.headerLength + variable.count)
            guard commentCount <= location.end - offset else {
                throw ArchiveOpenError.corruptedArchive
            }
            offset += commentCount

            let extra = try ZipExtraFields(variable.dropFirst(nameCount))
            var zip64 = Zip64Values(extra.zip64)
            let uncompressed32 = header.zipUInt32(at: 24)
            let compressed32 = header.zipUInt32(at: 20)
            let uncompressed = try zip64.sizeOrOffset(uncompressed32)
            let compressed = try zip64.sizeOrOffset(compressed32)
            let localOffset = try zip64.sizeOrOffset(header.zipUInt32(at: 42))
            guard try zip64.disk(header.zipUInt16(at: 34)) == 0 else {
                throw ArchiveOpenError.unsupportedArchive
            }

            let name = variable.prefix(nameCount)
            let flags = header.zipUInt16(at: 8)
            let method = header.zipUInt16(at: 10)
            let unicodePath = ZipEntryPath.unicodeOverride(for: name, flags: flags, field: extra.unicodePath)
            if let unicodePath {
                try security.chargeNameBytes(UInt64(unicodePath.count))
                try ArchiveEntrySecurity.checkComponentLimit(unicodePath, limit: limits.maxPathComponents)
            }
            try ArchiveEntrySecurity.checkComponentLimit(name, limit: limits.maxPathComponents)
            let path = try ZipEntryPath(name: name, flags: flags, unicodePath: unicodePath,
                                        host: header[header.startIndex + 5], attributes: header.zipUInt32(at: 38))
            guard paths.updateValue(path, forKey: path.collisionKey) == nil else {
                throw ArchiveOpenError.duplicatePath(path.value)
            }
            if path.needsCP437CollisionKey {
                // Both decoders use the same bounded input and slash separators.
                // Charge again before allocating the alternate component key.
                try security.chargeNameBytes(UInt64(nameCount))
                let alternate = try ZipEntryPath.cp437CollisionKey(for: name)
                if alternate != path.collisionKey, paths.updateValue(path, forKey: alternate) != nil {
                    throw ArchiveOpenError.duplicatePath(path.value)
                }
            }
            if !path.isIgnored, path.kind == .file, (flags & 0x0041 != 0 || method == 99) {
                throw ArchiveOpenError.encryptedArchive
            }
            try security.chargeUncompressedBytes(uncompressed)
            guard !ArchiveEntrySecurity.ratioExceeded(uncompressed, compressed, limits: limits) else {
                throw ArchiveOpenError.compressionRatioExceeded(limit: limits.maxCompressionRatio)
            }
            if path.isIgnored { continue }

            let entry = ArchiveEntry(path: path.value, kind: path.kind)
            entries.append(entry)
            records[entry.id] = ZipRecord(
                entry: entry, name: Array(name), flags: flags, method: method, crc: header.zipUInt32(at: 16),
                compressed: compressed, uncompressed: uncompressed, localOffset: localOffset,
                usesZip64Sizes: compressed32 == .max || uncompressed32 == .max
            )
        }
        try Task.checkCancellation()
        guard security.entryCount == location.count else { throw ArchiveOpenError.corruptedArchive }
        // The immediate lexicographic successor is enough to detect an implicit
        // directory below a file, including canonically equivalent Unicode spellings.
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
        try Task.checkCancellation()
        start = location.start
        self.entries = entries
        self.records = records
    }

    private struct Location {
        let start: UInt64
        let end: UInt64
        let count: UInt64

        init(start: UInt64, size: UInt64, end: UInt64, count: UInt64) throws {
            guard start <= end, size == end - start else { throw ArchiveOpenError.corruptedArchive }
            self.start = start
            self.end = end
            self.count = count
        }
    }

    private static func endRecord(in input: ZipInput) throws -> (offset: UInt64, bytes: ArraySlice<UInt8>) {
        let length = 22
        let end = input.byteCount
        let lowerBound = end - min(end, UInt64(length + Int(UInt16.max)))
        var start = end - min(end, UInt64(length))
        var window = try input.readBytes(at: start, count: Int(end - start), before: end)
        var preciseReads = 8
        while true {
            if window.count >= length {
                for index in stride(from: window.count - length, through: 0, by: -1) where window[index] == 0x50 {
                    let offset = start + UInt64(index)
                    if window.zipUInt32(at: index) == 0x06054b50,
                       UInt64(window.zipUInt16(at: index + 20)) == end - offset - UInt64(length) {
                        return (offset, window[index..<(index + length)])
                    }
                }
            }
            guard start > lowerBound else { break }
            try Task.checkCancellation()
            let step: Int
            if preciseReads > 0 {
                // Limit speculative I/O for short comments: preceding local data
                // may be inaccessible on a positional/lazy byte source.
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
            // Retain the 21 bytes needed by an end record straddling two blocks.
            window = prefix + window.prefix(length - 1)
            start = next
        }
        if start == 0, window.count >= 4,
           [0x04034b50, 0x02014b50, 0x06054b50, 0x06064b50].contains(window.zipUInt32(at: 0)) {
            throw ArchiveOpenError.corruptedArchive
        }
        throw ArchiveOpenError.notZipArchive
    }

    private static func locate(in input: ZipInput) throws -> Location {
        let (eocd, record) = try endRecord(in: input)
        let disk = record.zipUInt16(at: 4)
        let centralDisk = record.zipUInt16(at: 6)
        let diskCount = record.zipUInt16(at: 8)
        let count = record.zipUInt16(at: 10)
        let size = record.zipUInt32(at: 12)
        let offset = record.zipUInt32(at: 16)
        let classicFits = UInt64(offset) + UInt64(size) == eocd
        if !classicFits, eocd >= 20 {
            let locatorOffset = eocd - 20
            let locator = try input.read(at: locatorOffset, count: 20, before: eocd)
            if locator.zipUInt32(at: 0) == 0x07064b50 {
                guard locator.zipUInt32(at: 4) == 0, locator.zipUInt32(at: 16) == 1,
                      (disk == 0 || disk == .max), (centralDisk == 0 || centralDisk == .max) else {
                    throw ArchiveOpenError.unsupportedArchive
                }
                let zip64Offset = locator.zipUInt64(at: 8)
                let zip64 = try input.read(at: zip64Offset, count: 56, before: locatorOffset)
                let zip64Size = zip64.zipUInt64(at: 4)
                guard zip64.zipUInt32(at: 0) == 0x06064b50,
                      zip64Size >= 44, zip64Size == locatorOffset - zip64Offset - 12 else {
                    throw ArchiveOpenError.corruptedArchive
                }
                guard zip64.zipUInt32(at: 16) == 0, zip64.zipUInt32(at: 20) == 0 else {
                    throw ArchiveOpenError.unsupportedArchive
                }
                let realDiskCount = zip64.zipUInt64(at: 24)
                let realCount = zip64.zipUInt64(at: 32)
                let realSize = zip64.zipUInt64(at: 40)
                let realOffset = zip64.zipUInt64(at: 48)
                guard realDiskCount == realCount else { throw ArchiveOpenError.corruptedArchive }
                guard (diskCount == .max || UInt64(diskCount) == realDiskCount),
                      (count == .max || UInt64(count) == realCount),
                      (size == .max || UInt64(size) == realSize),
                      (offset == .max || UInt64(offset) == realOffset) else {
                    throw ArchiveOpenError.corruptedArchive
                }
                return try Location(start: realOffset, size: realSize, end: zip64Offset, count: realCount)
            }
        }
        guard disk == 0, centralDisk == 0 else { throw ArchiveOpenError.unsupportedArchive }
        guard diskCount == count else { throw ArchiveOpenError.corruptedArchive }
        return try Location(start: UInt64(offset), size: UInt64(size), end: eocd, count: UInt64(count))
    }
}

func zipCRC32(_ initial: uLong, _ bytes: UnsafeBufferPointer<UInt8>) -> uLong {
    crc32(initial, bytes.baseAddress, uInt(bytes.count))
}
