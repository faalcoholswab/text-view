import Foundation

/// External codecs must enforce `ArchiveOpenLimits` and the `ArchiveOpening` contract.
/// 7z providers receive the validated byte source, or can prepare a local file via `SevenZipFileSourceProvider`.
public protocol ArchiveCodecProvider: Sendable {
    var formats: Set<ArchiveFormat> { get }
    func open(fileURL: URL, format: ArchiveFormat, limits: ArchiveOpenLimits) throws -> any ArchiveReading
    func open(source: any RandomAccessByteSource, format: ArchiveFormat, limits: ArchiveOpenLimits) throws -> any ArchiveReading
    /// When false, neither opening nor the returned reader may use a shared disk cache.
    func open(
        fileURL: URL, format: ArchiveFormat, limits: ArchiveOpenLimits, allowsDiskCache: Bool
    ) throws -> any ArchiveReading
    func open(
        source: any RandomAccessByteSource, format: ArchiveFormat, limits: ArchiveOpenLimits, allowsDiskCache: Bool
    ) throws -> any ArchiveReading
}

/// A file-backed 7z codec can bind its native handle and cache policy before preflight.
/// The prepared file must open its reader on the same handle used for positional reads.
public protocol SevenZipFileSourceProvider: ArchiveCodecProvider {
    func prepareSevenZipFile(fileURL: URL, allowsDiskCache: Bool) throws -> any SevenZipFileOpening
}

/// The reader must use the supplied capture for both indexing and entry reads.
public protocol SevenZipFileOpening: RandomAccessByteSource {
    func open(validatedHeader: SevenZipHeaderPreflight.Capture) throws -> any ArchiveReading
}

extension ArchiveCodecProvider {
    public func open(
        source: any RandomAccessByteSource, format: ArchiveFormat, limits: ArchiveOpenLimits
    ) throws -> any ArchiveReading {
        throw ArchiveFormatError.unsupportedFormat(format)
    }

    // Legacy providers did not promise a cache policy. Only use them for cache-eligible opens.
    public func open(
        fileURL: URL, format: ArchiveFormat, limits: ArchiveOpenLimits, allowsDiskCache: Bool
    ) throws -> any ArchiveReading {
        guard allowsDiskCache else { throw ArchiveFormatError.unsupportedFormat(format) }
        return try open(fileURL: fileURL, format: format, limits: limits)
    }

    public func open(
        source: any RandomAccessByteSource, format: ArchiveFormat, limits: ArchiveOpenLimits, allowsDiskCache: Bool
    ) throws -> any ArchiveReading {
        guard allowsDiskCache else { throw ArchiveFormatError.unsupportedFormat(format) }
        return try open(source: source, format: format, limits: limits)
    }
}

public final class ArchiveCodecRegistry: @unchecked Sendable {
    public static let shared = ArchiveCodecRegistry()

    private let lock = NSLock()
    private var providers: [ArchiveFormat: any ArchiveCodecProvider] = [:]

    public init() {}

    /// Later registrations replace earlier ones for the declared formats.
    public func register(_ provider: any ArchiveCodecProvider) {
        let formats = provider.formats
        lock.withLock {
            for format in formats { providers[format] = provider }
        }
    }

    fileprivate func provider(for format: ArchiveFormat) -> (any ArchiveCodecProvider)? {
        lock.withLock { providers[format] }
    }
}

/// Opens by signature; the filename never overrides the bytes.
public struct ArchiveOpener: ArchiveOpening {
    private enum Input: Sendable {
        case file(URL)
        case source(any RandomAccessByteSource)

        func open(
            using provider: any ArchiveCodecProvider, format: ArchiveFormat, limits: ArchiveOpenLimits,
            allowsDiskCache: Bool
        ) throws -> any ArchiveReading {
            switch self {
            case .file(let url):
                return try provider.open(fileURL: url, format: format, limits: limits, allowsDiskCache: allowsDiskCache)
            case .source(let source):
                return try provider.open(source: source, format: format, limits: limits, allowsDiskCache: allowsDiskCache)
            }
        }
    }

    private let input: Input
    private let registry: ArchiveCodecRegistry
    private let allowsDiskCache: Bool

    public init(fileURL: URL, allowsDiskCache: Bool = true) {
        self.init(fileURL: fileURL, registry: .shared, allowsDiskCache: allowsDiskCache)
    }

    public init(fileURL: URL, registry: ArchiveCodecRegistry, allowsDiskCache: Bool = true) {
        input = .file(fileURL)
        self.registry = registry
        self.allowsDiskCache = allowsDiskCache
    }

    public init(source: any RandomAccessByteSource, allowsDiskCache: Bool = true) {
        self.init(source: source, registry: .shared, allowsDiskCache: allowsDiskCache)
    }

    public init(source: any RandomAccessByteSource, registry: ArchiveCodecRegistry, allowsDiskCache: Bool = true) {
        input = .source(source)
        self.registry = registry
        self.allowsDiskCache = allowsDiskCache
    }

    public func open(limits: ArchiveOpenLimits) throws -> any ArchiveReading {
        try Task.checkCancellation()
        let source: any RandomAccessByteSource
        switch input {
        case .file(let url):
            source = try ArchiveFormatDetector.makeFileSource(url)
        case .source(let bytes):
            source = bytes
        }
        let format = try ArchiveFormatDetector.detect(source: source)
        if format == nil || format == .zip {
            let zip: ZipArchiveReader
            do {
                zip = try ZipArchiveReader(source: source, limits: limits)
            } catch ArchiveOpenError.notZipArchive {
                if format == .zip { throw ArchiveOpenError.corruptedArchive }
                throw ArchiveFormatError.unsupportedFormat(nil)
            }
            guard let provider = registry.provider(for: .zip) else { return zip }
            return ZIPCodecFallback(zip: zip) { [input, allowsDiskCache] in
                try input.open(using: provider, format: .zip, limits: limits, allowsDiskCache: allowsDiskCache)
            }
        }
        guard let format else { throw ArchiveFormatError.unsupportedFormat(nil) }
        let provider = registry.provider(for: format)
        guard let provider else { throw ArchiveFormatError.unsupportedFormat(format) }
        if format == .sevenZip {
            if case .file(let url) = input, let fileProvider = provider as? any SevenZipFileSourceProvider {
                let file = try fileProvider.prepareSevenZipFile(fileURL: url, allowsDiskCache: allowsDiskCache)
                let header = try SevenZipHeaderPreflight.capture(source: file, limits: limits)
                return try file.open(validatedHeader: header)
            }
            let header = try SevenZipHeaderPreflight.capture(source: source, limits: limits)
            return try provider.open(source: header, format: format, limits: limits, allowsDiskCache: allowsDiskCache)
        }
        return try input.open(using: provider, format: format, limits: limits, allowsDiskCache: allowsDiskCache)
    }
}

/// The pure reader owns the index, public IDs and integrity checks. A codec is
/// consulted only for BZip2 or LZMA payloads, never to recover a rejected ZIP.
private final class ZIPCodecFallback: ArchiveReading, @unchecked Sendable {
    private struct Index {
        let reader: any ArchiveReading
        let files: [String: ArchiveEntry.ID]
    }

    private let zip: ZipArchiveReader
    private let openCodec: @Sendable () throws -> any ArchiveReading
    private let lock = NSLock()
    private var index: Index?

    init(zip: ZipArchiveReader, openCodec: @escaping @Sendable () throws -> any ArchiveReading) {
        self.zip = zip
        self.openCodec = openCodec
    }

    func listEntries() throws -> [ArchiveEntry] { try zip.listEntries() }
    func declaredSize(id: ArchiveEntry.ID) -> UInt64? { zip.declaredSize(id: id) }

    func readEntry(id: ArchiveEntry.ID, maxOutputBytes: UInt64) throws -> Data {
        do {
            return try zip.readEntry(id: id, maxOutputBytes: maxOutputBytes)
        } catch ArchiveReadError.unsupportedCompressionMethod(let method) where method == 12 || method == 14 {
            return try zip.readWithExternalCodec(id: id, maxOutputBytes: maxOutputBytes) { entry, size in
                let index = try codecIndex()
                guard let externalID = index.files[Self.key(entry.path)],
                      index.reader.declaredSize(id: externalID) == size else {
                    throw ArchiveReadError.corruptedEntry
                }
                return try index.reader.readEntry(id: externalID, maxOutputBytes: size)
            }
        }
    }

    private func codecIndex() throws -> Index {
        try lock.withLock {
            if let index { return index }
            let reader = try openCodec()
            var files: [String: ArchiveEntry.ID] = [:]
            for entry in try reader.listEntries() where entry.kind == .file {
                try Task.checkCancellation()
                guard files.updateValue(entry.id, forKey: Self.key(entry.path)) == nil else {
                    throw ArchiveOpenError.duplicatePath(entry.path)
                }
            }
            let result = Index(reader: reader, files: files)
            index = result
            return result
        }
    }

    private static func key(_ path: String) -> String { path.precomposedStringWithCanonicalMapping }
}
