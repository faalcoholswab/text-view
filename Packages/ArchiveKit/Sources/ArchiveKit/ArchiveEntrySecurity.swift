/// Metadata budgets for an archive index. Charge every member, even entries the
/// reader won't expose. Decoders must also validate the bytes they actually emit.
public struct ArchiveEntrySecurity: Sendable {
    public private(set) var entryCount: UInt64 = 0
    private let limits: ArchiveOpenLimits
    private var remainingBytes: UInt64
    private var remainingNameBytes: UInt64

    public init(limits: ArchiveOpenLimits) {
        self.limits = limits
        remainingBytes = limits.maxTotalUncompressedBytes
        remainingNameBytes = limits.maxIndexNameBytes
    }

    public mutating func register(path: String, kind: ArchiveEntry.Kind, uncompressedBytes: UInt64) throws {
        try countEntry()
        try chargeNameBytes(UInt64(path.utf8.count))
        try Self.checkComponentLimit(path.utf8, limit: limits.maxPathComponents)
        _ = try Self.components(of: path)
        try Self.validateKind(kind, path: path)
        try chargeUncompressedBytes(uncompressedBytes)
    }

    /// For formats without independent compressed entry lengths (e.g. solid archives).
    public func checkArchiveRatio(compressedBytes: UInt64) throws {
        if Self.ratioExceeded(limits.maxTotalUncompressedBytes - remainingBytes, compressedBytes, limits: limits) {
            throw ArchiveOpenError.compressionRatioExceeded(limit: limits.maxCompressionRatio)
        }
    }

    mutating func countEntry() throws {
        guard entryCount < limits.maxEntryCount else {
            throw ArchiveOpenError.entryCountLimitExceeded(limit: limits.maxEntryCount)
        }
        entryCount += 1
    }

    mutating func chargeNameBytes(_ bytes: UInt64) throws {
        try Self.checkPathByteLimit(bytes, limit: limits.maxPathBytes)
        guard bytes <= remainingNameBytes else {
            throw ArchiveOpenError.indexNameByteLimitExceeded(limit: limits.maxIndexNameBytes)
        }
        remainingNameBytes -= bytes
    }

    mutating func chargeUncompressedBytes(_ bytes: UInt64) throws {
        guard bytes <= limits.maxEntryBytes else {
            throw ArchiveOpenError.entryTooLarge(limit: limits.maxEntryBytes)
        }
        guard bytes <= remainingBytes else {
            throw ArchiveOpenError.totalUncompressedLimitExceeded(limit: limits.maxTotalUncompressedBytes)
        }
        remainingBytes -= bytes
    }

    static func validateKind(_ kind: ArchiveEntry.Kind, path: String) throws {
        switch kind {
        case .file, .directory: break
        case .symlink, .hardlink: throw ArchiveOpenError.disallowedLink(path)
        case .other: throw ArchiveOpenError.unsupportedEntryType(path)
        }
    }

    static func checkComponentLimit(_ bytes: some BidirectionalCollection<UInt8>, limit: UInt64) throws {
        guard !bytes.isEmpty, limit != .max else { return }
        var count: UInt64 = 1
        for byte in bytes.dropLast(bytes.last == 0x2f ? 1 : 0) where byte == 0x2f {
            count += 1
            if count > limit { break }
        }
        guard count <= limit else { throw ArchiveOpenError.pathComponentLimitExceeded(limit: limit) }
    }

    static func checkPathByteLimit(_ bytes: UInt64, limit: UInt64) throws {
        guard bytes <= limit else { throw ArchiveOpenError.pathByteLimitExceeded(limit: limit) }
    }

    static func components(of path: String) throws -> [String] {
        let bytes = path.utf8
        guard let first = bytes.first, first != 0x2f,
              !bytes.contains(where: { $0 == 0 || $0 == 0x3a || $0 == 0x5c }) else {
            throw ArchiveOpenError.unsafePath(path)
        }
        let body = bytes.dropLast(bytes.last == 0x2f ? 1 : 0)
        let components = body.split(separator: 0x2f, omittingEmptySubsequences: false)
        guard !components.contains(where: {
            $0.isEmpty || $0.elementsEqual([0x2e]) || $0.elementsEqual([0x2e, 0x2e])
        }) else {
            throw ArchiveOpenError.unsafePath(path)
        }
        return components.map { String(decoding: $0, as: UTF8.self) }
    }

    static func ratioExceeded(_ output: UInt64, _ compressed: UInt64, limits: ArchiveOpenLimits) -> Bool {
        guard output > limits.compressionRatioFloorBytes, limits.maxCompressionRatio != .max else { return false }
        let (budget, overflow) = compressed.multipliedReportingOverflow(by: limits.maxCompressionRatio)
        return !overflow && output > budget
    }

    /// A decoder cannot consume another entry's share of the archive-wide budget.
    public static func checkOutputSize(
        _ bytes: UInt64, declared: UInt64, callerLimit: UInt64, limits: ArchiveOpenLimits,
        compressedBytes: UInt64? = nil
    ) throws {
        guard bytes <= callerLimit else { throw ArchiveReadError.outputLimitExceeded(limit: callerLimit) }
        guard bytes <= limits.maxEntryBytes else { throw ArchiveReadError.entryTooLarge(limit: limits.maxEntryBytes) }
        if let compressedBytes, ratioExceeded(bytes, compressedBytes, limits: limits) {
            throw ArchiveReadError.compressionRatioExceeded(limit: limits.maxCompressionRatio)
        }
        guard bytes <= declared, bytes <= UInt64(Int.max) else { throw ArchiveReadError.corruptedEntry }
    }
}
