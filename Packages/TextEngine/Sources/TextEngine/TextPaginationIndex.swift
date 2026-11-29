import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// The typesetting values a page cutter consumes, exactly as it consumes them: the resolved font
/// and point size, paragraph values in points and the page's text area to the bit.
public struct TextPageTypesettingKey: Sendable, Hashable, Codable {
    /// Which cutter measures pages, such as TextKit lines or Core Text vertical columns.
    public var cutter: String
    public var pageWidth: Double
    public var pageHeight: Double
    /// The resolved font's PostScript name and point size (after Dynamic Type scaling).
    public var fontName: String
    public var fontSize: Double
    public var lineHeightMultiple: Double
    /// Kerning in points; 0 leaves the font's own kerning.
    public var kern: Double
    public var paragraphSpacing: Double
    /// The first-line head indent in points.
    public var firstLineIndent: Double
    /// The text alignment as applied (a platform raw value).
    public var alignment: Int
    public var hyphenationFactor: Double

    public init(
        cutter: String, pageWidth: Double, pageHeight: Double, fontName: String, fontSize: Double,
        lineHeightMultiple: Double, kern: Double, paragraphSpacing: Double, firstLineIndent: Double,
        alignment: Int, hyphenationFactor: Double
    ) {
        self.cutter = cutter
        self.pageWidth = pageWidth
        self.pageHeight = pageHeight
        self.fontName = fontName
        self.fontSize = fontSize
        self.lineHeightMultiple = lineHeightMultiple
        self.kern = kern
        self.paragraphSpacing = paragraphSpacing
        self.firstLineIndent = firstLineIndent
        self.alignment = alignment
        self.hyphenationFactor = hyphenationFactor
    }
}

/// Everything a page cut depends on. Its `cacheKey` is a SHA-256 of a canonical description, so it
/// is stable across launches and processes (unlike `Hasher`, which is seeded per process).
public struct TextPaginationFingerprint: Sendable, Hashable, Codable {
    /// Bump when the paginator's cutting rules change, so older indexes stop matching.
    public static let formatVersion = 3

    /// The library book the file belongs to, so a book's indexes can be dropped together.
    public var documentID: String
    public var fileSize: UInt64
    /// A hash of the exact bytes that were cut.
    public var contentIdentity: String
    public var encodingID: String
    /// The reflow plan applied to the display text.
    public var lineBreakMode: String
    public var typesetting: TextPageTypesettingKey
    /// The OS build: a text-system update may typeset the same text differently.
    public var osVersionSalt: String

    public init(
        documentID: String, fileSize: UInt64, contentIdentity: String, encodingID: String,
        lineBreakMode: String, typesetting: TextPageTypesettingKey, osVersionSalt: String
    ) {
        self.documentID = documentID
        self.fileSize = fileSize
        self.contentIdentity = contentIdentity
        self.encodingID = encodingID
        self.lineBreakMode = lineBreakMode
        self.typesetting = typesetting
        self.osVersionSalt = osVersionSalt
    }

    /// Length-prefixed fields and exact double bit patterns: no locale, no ambiguity between fields.
    public var canonicalDescription: String {
        var out = "v=\(Self.formatVersion);"
        func add(_ name: String, _ value: String) { out += "\(name)=\(value.utf8.count):\(value);" }
        func add(_ name: String, _ value: Double) { add(name, String(value.bitPattern, radix: 16)) }
        add("doc", documentID)
        add("size", String(fileSize))
        add("content", contentIdentity)
        add("enc", encodingID)
        add("breaks", lineBreakMode)
        add("cutter", typesetting.cutter)
        add("w", typesetting.pageWidth)
        add("h", typesetting.pageHeight)
        add("font", typesetting.fontName)
        add("pt", typesetting.fontSize)
        add("lh", typesetting.lineHeightMultiple)
        add("kern", typesetting.kern)
        add("ps", typesetting.paragraphSpacing)
        add("indent", typesetting.firstLineIndent)
        add("align", String(typesetting.alignment))
        add("hyph", typesetting.hyphenationFactor)
        add("os", osVersionSalt)
        return out
    }

    public var cacheKey: String { TextSHA256.hexDigest(of: canonicalDescription.utf8) }
}

/// One page of the whole file: source bytes `startByteOffset..<endByteOffset`.
public struct TextPageCheckpoint: Sendable, Hashable, Codable {
    public let pageIndex: Int
    public let startByteOffset: UInt64
    public let endByteOffset: UInt64

    public init(pageIndex: Int, startByteOffset: UInt64, endByteOffset: UInt64) {
        self.pageIndex = pageIndex
        self.startByteOffset = startByteOffset
        self.endByteOffset = endByteOffset
    }
}

/// The exact page cut of a whole file for one fingerprint. Pages are contiguous: each ends where
/// the next starts, the first starts at the content start and a complete index ends at the file size.
public struct TextPaginationIndex: Sendable, Equatable {
    public let fingerprint: TextPaginationFingerprint
    public let fileSize: UInt64
    public private(set) var pages: [TextPageCheckpoint]
    public private(set) var isComplete: Bool

    public init(fingerprint: TextPaginationFingerprint, fileSize: UInt64, pages: [TextPageCheckpoint] = [], isComplete: Bool = false) {
        self.fingerprint = fingerprint
        self.fileSize = fileSize
        self.pages = pages
        self.isComplete = isComplete
    }

    public var pageCount: Int { pages.count }

    /// Appends the page after the last one, ignoring a page that would break contiguity.
    public mutating func append(startByteOffset: UInt64, endByteOffset: UInt64) {
        guard !isComplete, startByteOffset < endByteOffset, endByteOffset <= fileSize,
              pages.last.map({ $0.endByteOffset == startByteOffset }) ?? true else { return }
        pages.append(TextPageCheckpoint(pageIndex: pages.count, startByteOffset: startByteOffset, endByteOffset: endByteOffset))
    }

    public mutating func markComplete() {
        guard pages.last.map({ $0.endByteOffset == fileSize }) ?? (fileSize == 0) else { return }
        isComplete = true
    }

    /// The page holding `offset`: the last page starting at or before it. Offsets before the first
    /// page (a BOM) are on the first page and offsets at or past the end on the last. Nil when empty.
    public func pageIndex(forByteOffset offset: UInt64) -> Int? {
        guard !pages.isEmpty else { return nil }
        var low = 0
        var high = pages.count
        while low < high {
            let mid = low + (high - low) / 2
            if pages[mid].startByteOffset <= offset { low = mid + 1 } else { high = mid }
        }
        return max(0, low - 1)
    }

    public func page(forByteOffset offset: UInt64) -> TextPageCheckpoint? {
        pageIndex(forByteOffset: offset).map { pages[$0] }
    }

    // MARK: Encoding

    private static let magic: [UInt8] = Array("TPX1".utf8)
    private static let digestLength = 32

    /// A compact binary form ending in a SHA-256 of everything before it.
    public func encoded() -> Data {
        var bytes = Self.magic
        func put32(_ value: UInt32) { for shift in stride(from: 24, through: 0, by: -8) { bytes.append(UInt8(truncatingIfNeeded: value >> UInt32(shift))) } }
        func put64(_ value: UInt64) { for shift in stride(from: 56, through: 0, by: -8) { bytes.append(UInt8(truncatingIfNeeded: value >> UInt64(shift))) } }
        let description = Array(fingerprint.canonicalDescription.utf8)
        put32(UInt32(TextPaginationFingerprint.formatVersion))
        put32(UInt32(description.count))
        bytes += description
        put64(fileSize)
        bytes.append(isComplete ? 1 : 0)
        put64(UInt64(pages.count))
        bytes.reserveCapacity(bytes.count + pages.count * 16 + Self.digestLength)
        for page in pages {
            put64(page.startByteOffset)
            put64(page.endByteOffset)
        }
        var hash = TextSHA256()
        hash.update(bytes)
        bytes += hash.finalize()
        return Data(bytes)
    }

    /// Nil for anything damaged, truncated, from another format version, or cut for another fingerprint.
    public init?(decoding data: Data, expecting fingerprint: TextPaginationFingerprint) {
        let bytes = [UInt8](data)
        guard bytes.count >= Self.magic.count + 4 + 4 + 8 + 1 + 8 + Self.digestLength,
              Array(bytes.prefix(Self.magic.count)) == Self.magic else { return nil }
        let body = bytes.count - Self.digestLength
        var hash = TextSHA256()
        hash.update(bytes[..<body])
        guard hash.finalize() == Array(bytes[body...]) else { return nil }
        var cursor = Self.magic.count
        func take(_ count: Int) -> ArraySlice<UInt8>? {
            guard count >= 0, body - cursor >= count else { return nil }
            defer { cursor += count }
            return bytes[cursor..<(cursor + count)]
        }
        func get64() -> UInt64? { take(8).map { $0.reduce(UInt64(0)) { $0 << 8 | UInt64($1) } } }
        func get32() -> UInt32? { take(4).map { $0.reduce(UInt32(0)) { $0 << 8 | UInt32($1) } } }
        guard get32() == UInt32(TextPaginationFingerprint.formatVersion),
              let descriptionLength = get32(), let description = take(Int(descriptionLength)),
              String(decoding: description, as: UTF8.self) == fingerprint.canonicalDescription,
              let fileSize = get64(), fileSize == fingerprint.fileSize,
              let completeFlag = take(1)?.first, completeFlag <= 1,
              let count = get64(), count <= UInt64((body - cursor) / 16), UInt64(body - cursor) == count * 16 else { return nil }
        var pages: [TextPageCheckpoint] = []
        pages.reserveCapacity(Int(count))
        for index in 0..<Int(count) {
            guard let start = get64(), let end = get64(), start < end, end <= fileSize,
                  pages.last.map({ $0.endByteOffset == start }) ?? true else { return nil }
            pages.append(TextPageCheckpoint(pageIndex: index, startByteOffset: start, endByteOffset: end))
        }
        let isComplete = completeFlag == 1
        if isComplete { guard pages.last.map({ $0.endByteOffset == fileSize }) ?? (fileSize == 0) else { return nil } }
        self.init(fingerprint: fingerprint, fileSize: fileSize, pages: pages, isComplete: isComplete)
    }
}

/// Pagination indexes on disk, one file per fingerprint, evicted least recently used first once
/// the directory exceeds `sizeLimit` bytes. Damaged or mismatched files read as a miss and are removed.
public final class TextPaginationCache: @unchecked Sendable {
    public static let defaultSizeLimit = 16 * 1024 * 1024
    private static let fileExtension = "tpx"
    private static let stagingExtension = "tmp"

    private static var writeProtection: Data.WritingOptions {
        #if os(iOS)
        return .completeFileProtectionUntilFirstUserAuthentication
        #else
        return []
        #endif
    }

    /// Every instance for a directory shares its publication state and disk serialization.
    private final class State: @unchecked Sendable {
        let scope = UUID()
        let disk = NSRecursiveLock()
        let tokens = NSLock()
        var staging: [String: String] = [:] // Staging name to document ID; guarded by disk.
        var epochs: [String: UInt64] = [:]
        var globalEpoch: UInt64 = 0
        var liveTokens: Set<UUID> = []
        var readerEpochs: [String: UInt64] = [:]
        var transitions: [UUID: Set<String>] = [:]
        var vaultDocuments: Set<String> = []
    }

    private final class DirectoryStates: @unchecked Sendable {
        private let lock = NSLock()
        private var states: [String: State] = [:]

        func state(for path: String) -> State {
            lock.withLock {
                if let state = states[path] { return state }
                let state = State()
                states[path] = state
                return state
            }
        }
    }

    private static let directoryStates = DirectoryStates()

    public let directory: URL
    public let sizeLimit: Int
    private let now: @Sendable () -> Date
    private let state: State

    public init(directory: URL, sizeLimit: Int = TextPaginationCache.defaultSizeLimit, now: @escaping @Sendable () -> Date = { Date() }) {
        // Resolve the trusted parent (e.g. the system's /var alias), never the cache leaf.
        let directory = directory.standardizedFileURL.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(directory.lastPathComponent, isDirectory: false)
        self.directory = directory
        self.sizeLimit = max(0, sizeLimit)
        self.now = now
        state = Self.directoryStates.state(for: directory.path)
    }

    public func fileURL(for fingerprint: TextPaginationFingerprint) -> URL {
        directory.appendingPathComponent("\(Self.safeName(fingerprint.documentID))_\(fingerprint.cacheKey).\(Self.fileExtension)")
    }

    public func load(_ fingerprint: TextPaginationFingerprint) -> TextPaginationIndex? {
        state.disk.withLock { loadLocked(fingerprint) }
    }

    public func load(_ fingerprint: TextPaginationFingerprint, token: PublicationToken) -> TextPaginationIndex? {
        state.disk.withLock {
            guard token.documentID == fingerprint.documentID,
                  state.tokens.withLock({ isLive(token) }) else { return nil }
            return loadLocked(fingerprint)
        }
    }

    private func loadLocked(_ fingerprint: TextPaginationFingerprint) -> TextPaginationIndex? {
        guard (try? directoryExists()) == true else { return nil }
        let url = fileURL(for: fingerprint)
        guard let fd = url.withUnsafeFileSystemRepresentation({ $0.map { open($0, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK) } }),
              fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              let data = try? (file.readToEnd() ?? Data()) else { return nil }
        guard let index = TextPaginationIndex(decoding: data, expecting: fingerprint) else {
            try? unlinkIfPresent(url)
            return nil
        }
        touch(url)
        return index
    }

    /// Taken before an index is computed; `store(_:token:)` publishes the index only if no purge of
    /// its document (or of the whole cache) happened since and the token was not revoked. A token
    /// publishes at most once.
    public struct PublicationToken: Sendable, Equatable {
        fileprivate let documentID: String
        fileprivate let epoch: UInt64
        fileprivate let globalEpoch: UInt64
        fileprivate let serial: UUID
    }

    /// A public reader takes this before opening its snapshot, not for each pagination job.
    public struct ReaderLease: Sendable {
        fileprivate let documentID: String
        fileprivate let epoch: UInt64
        fileprivate let scope: UUID
    }

    public struct VaultTransition: Sendable {
        fileprivate let id: UUID
    }

    public func readerLease(documentID: String) -> ReaderLease? {
        state.tokens.withLock {
            guard !isFenced(documentID) else { return nil }
            return ReaderLease(documentID: documentID, epoch: state.readerEpochs[documentID, default: 0], scope: state.scope)
        }
    }

    public func beginVaultTransition(documentIDs: Set<String>) -> VaultTransition {
        state.tokens.withLock {
            let transition = VaultTransition(id: UUID())
            state.transitions[transition.id] = documentIDs
            for id in documentIDs {
                state.readerEpochs[id, default: 0] &+= 1
                state.epochs[id, default: 0] &+= 1
            }
            return transition
        }
    }

    /// Keep only committed IDs fenced; readers predating the attempt never regain their lease.
    public func endVaultTransition(_ transition: VaultTransition, movedDocumentIDs: Set<String>) {
        state.tokens.withLock {
            guard let reserved = state.transitions.removeValue(forKey: transition.id) else { return }
            state.vaultDocuments.formUnion(reserved.intersection(movedDocumentIDs))
        }
    }

    public func leaveVault(documentIDs: Set<String>) {
        state.tokens.withLock { state.vaultDocuments.subtract(documentIDs) }
    }

    public func publicationToken(for lease: ReaderLease) -> PublicationToken? {
        state.tokens.withLock {
            guard lease.scope == state.scope, lease.epoch == state.readerEpochs[lease.documentID, default: 0],
                  !isFenced(lease.documentID) else { return nil }
            return makeToken(documentID: lease.documentID)
        }
    }

    public func publicationToken(documentID: String) -> PublicationToken {
        state.tokens.withLock { makeToken(documentID: documentID) }
    }

    /// Call with the token lock held.
    private func makeToken(documentID: String) -> PublicationToken {
        let serial = UUID()
        if !isFenced(documentID) { state.liveTokens.insert(serial) }
        return PublicationToken(
            documentID: documentID, epoch: state.epochs[documentID, default: 0], globalEpoch: state.globalEpoch, serial: serial
        )
    }

    /// Ends `token`: a store with it afterwards publishes nothing. A cancelled job's index
    /// is either already published or never is. Revoking twice is harmless.
    public func revoke(_ token: PublicationToken) {
        state.tokens.withLock { _ = state.liveTokens.remove(token.serial) }
    }

    /// Written to a temporary file and renamed over the old one, so a reader never sees half a file.
    public func store(_ index: TextPaginationIndex) throws {
        try store(index, token: publicationToken(documentID: index.fingerprint.documentID))
    }

    /// `store(_:)` unless the index's document was purged after `token` was taken or the token was
    /// revoked. Revalidates at the atomic rename so revoking during encoding or writing wins.
    /// Returns whether the index was stored.
    @discardableResult
    public func store(_ index: TextPaginationIndex, token: PublicationToken) throws -> Bool {
        try store(index, token: token) { data, url in
            try data.write(to: url, options: Self.writeProtection.union(.withoutOverwriting))
        }
    }

    func store(
        _ index: TextPaginationIndex, token: PublicationToken, writeStaging: (Data, URL) throws -> Void
    ) throws -> Bool {
        state.disk.lock()
        defer { state.disk.unlock() }
        defer { revoke(token) }
        guard token.documentID == index.fingerprint.documentID,
              state.tokens.withLock({ isLive(token) }) else { return false }
        if try !directoryExists() {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard try directoryExists() else { throw POSIXError(.ENOENT) }
        }
        let stagingName = UUID().uuidString + "." + Self.stagingExtension
        let staged = directory.appendingPathComponent(stagingName)
        let url = fileURL(for: index.fingerprint)
        state.staging[stagingName] = token.documentID
        defer {
            try? unlinkIfPresent(staged)
            state.staging.removeValue(forKey: stagingName)
        }
        try writeStaging(index.encoded(), staged)
        guard try directoryExists() else { throw POSIXError(.ENOENT) }
        let published = try state.tokens.withLock {
            guard isLive(token) else { return false }
            // The destination is in the same directory, so rename atomically replaces it.
            try staged.withUnsafeFileSystemRepresentation { source in
                try url.withUnsafeFileSystemRepresentation { destination in
                    guard let source, let destination else { throw POSIXError(.EINVAL) }
                    guard rename(source, destination) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                }
            }
            state.liveTokens.remove(token.serial)
            return true
        }
        guard published else { return false }
        touch(url)
        trimLocked()
        return true
    }

    /// These checks run under the short token lock, which never covers staging or enumeration.
    private func isLive(_ token: PublicationToken) -> Bool {
        state.liveTokens.contains(token.serial) && token.globalEpoch == state.globalEpoch
            && token.epoch == state.epochs[token.documentID, default: 0] && !isFenced(token.documentID)
    }

    private func isFenced(_ documentID: String) -> Bool {
        state.vaultDocuments.contains(documentID) || state.transitions.values.contains { $0.contains(documentID) }
    }

    public func removeAll(documentID: String) {
        try? purge(documentID: documentID, strict: false)
    }

    public func removeAll() {
        try? purge(documentID: nil, strict: false)
    }

    /// Revokes outstanding tokens and deletes every matching index and orphaned staging file.
    /// An inaccessible or unsafe location is a failure, not an empty cache.
    public func purge(documentID: String) throws {
        try purge(documentID: documentID, strict: true)
    }

    public func purge() throws {
        try purge(documentID: nil, strict: true)
    }

    private func purge(documentID: String?, strict: Bool) throws {
        try state.disk.withLock {
            state.tokens.withLock {
                if let documentID { state.epochs[documentID, default: 0] &+= 1 }
                else { state.globalEpoch &+= 1 }
            }
            // Other threads have finished staging by the time we take the disk lock.
            // A reentrant strict purge must fail rather than leave live staging behind.
            if strict, state.staging.values.contains(where: { documentID == nil || $0 == documentID }) {
                throw POSIXError(.EBUSY)
            }
            guard try directoryExists() else { return }
            // Enumerate and unlink against the same directory descriptor. A cache path
            // replaced by a symlink must not redirect either operation.
            let fd = try directory.withUnsafeFileSystemRepresentation { path in
                guard let path else { throw POSIXError(.EINVAL) }
                let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
                guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                return fd
            }
            guard let entries = fdopendir(fd) else {
                let code = errno
                _ = close(fd)
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            defer { closedir(entries) }
            let prefix = documentID.map { Self.safeName($0) + "_" }
            var firstError: Int32?
            while true {
                errno = 0
                guard let entry = readdir(entries) else {
                    if errno != 0, firstError == nil { firstError = errno }
                    break
                }
                withUnsafeBytes(of: &entry.pointee.d_name) { bytes in
                    guard let path = bytes.bindMemory(to: CChar.self).baseAddress else { return }
                    let name = String(cString: path)
                    guard state.staging[name] == nil,
                          Self.isStagingName(name) || ((name as NSString).pathExtension == Self.fileExtension
                              && (prefix.map { name.hasPrefix($0) } ?? true)) else { return }
                    if unlinkat(fd, path, 0) != 0, errno != ENOENT, firstError == nil { firstError = errno }
                }
            }
            if let firstError { throw POSIXError(POSIXErrorCode(rawValue: firstError) ?? .EIO) }
        }
    }

    public var totalSize: Int {
        state.disk.withLock { entries().reduce(0) { $0 + $1.size } }
    }

    public func trim() {
        state.disk.withLock { trimLocked() }
    }

    private func trimLocked() {
        let all = entries().sorted {
            ($0.isStaging ? 0 : 1, $0.date, $0.url.lastPathComponent)
                < ($1.isStaging ? 0 : 1, $1.date, $1.url.lastPathComponent)
        }
        var total = all.reduce(0) { $0 + $1.size }
        for oldest in all {
            guard oldest.isStaging || total > sizeLimit else { break }
            if (try? unlinkIfPresent(oldest.url)) != nil {
                total -= oldest.size
            }
        }
    }

    private func touch(_ url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: now()], ofItemAtPath: url.path)
    }

    private func entries() -> [(url: URL, size: Int, date: Date, isStaging: Bool)] {
        guard (try? directoryExists()) == true,
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        return names.compactMap { name in
            let isStaging = Self.isStagingName(name)
            guard (name as NSString).pathExtension == Self.fileExtension || isStaging,
                  state.staging[name] == nil else { return nil }
            let url = directory.appendingPathComponent(name)
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular else { return nil }
            let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
            let date = attributes[.modificationDate] as? Date ?? .distantPast
            return (url, size, date, isStaging)
        }
    }

    private static func isStagingName(_ name: String) -> Bool {
        let name = name as NSString
        return name.pathExtension == stagingExtension && UUID(uuidString: name.deletingPathExtension) != nil
    }

    private func directoryExists() throws -> Bool {
        let parent = directory.deletingLastPathComponent()
        guard parent.resolvingSymlinksInPath().path == parent.path else { throw POSIXError(.ELOOP) }
        return try directory.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw POSIXError(.EINVAL) }
            var info = stat()
            if lstat(path, &info) == 0 {
                guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { throw POSIXError(.ENOTDIR) }
                return true
            }
            let code = errno
            if code == ENOENT { return false }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    private func unlinkIfPresent(_ url: URL) throws {
        // Unlink the name itself; never follow a leaf symlink or recursively remove a directory.
        try url.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw POSIXError(.EINVAL) }
            if unlink(path) != 0 {
                let code = errno
                if code != ENOENT { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            }
        }
    }

    private static func safeName(_ id: String) -> String {
        let allowed = id.unicodeScalars.allSatisfy { ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || $0 == "-" }
        return allowed && !id.isEmpty && id.count <= 64 ? id : TextSHA256.hexDigest(of: id.utf8)
    }
}
