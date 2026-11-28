import Foundation

enum EPUBPath {
    struct Reference {
        /// Raw (still percent-encoded) path part, without query or fragment.
        let path: Substring
        /// Raw fragment without `#`, if present.
        let fragment: Substring?
    }

    static func split(_ href: String) -> Reference {
        let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
        let hash = trimmed.firstIndex(of: "#")
        let beforeFragment = trimmed[..<(hash ?? trimmed.endIndex)]
        let query = beforeFragment.firstIndex(of: "?")
        return Reference(
            path: beforeFragment[..<(query ?? beforeFragment.endIndex)],
            fragment: hash.map { trimmed[trimmed.index(after: $0)...] }
        )
    }

    struct BaseDirectory {
        let isValid: Bool
        let components: ArraySlice<ArraySlice<UInt8>>

        init(filePath: String) {
            guard EPUBPath.isSafeText(filePath) else {
                isValid = false
                components = []
                return
            }
            isValid = true
            components = EPUBPath.components(filePath).dropLast()
        }
    }

    /// Percent-decodes bytes; a `%` not followed by two hex digits stays literal.
    /// Returns nil when the decoded bytes are not valid UTF-8.
    static func percentDecode(_ value: Substring) -> String? {
        guard value.utf8.contains(0x25) else { return String(value) }
        let utf8 = Array(value.utf8)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(utf8.count)
        var index = 0
        while index < utf8.count {
            if utf8[index] == 0x25, index + 2 < utf8.count,
               let high = hex(utf8[index + 1]), let low = hex(utf8[index + 2]) {
                bytes.append(high << 4 | low)
                index += 3
            } else {
                bytes.append(utf8[index])
                index += 1
            }
        }
        let decoded = String(decoding: bytes, as: UTF8.self)
        return decoded.utf8.elementsEqual(bytes) ? decoded : nil
    }

    /// Joins a decoded relative path onto the directory of `base` (a file path, "" = root)
    /// and folds `.`/`..`. Returns nil for absolute paths, NUL, backslash, colon
    /// (schemes and drive letters) or anything escaping the archive root.
    /// Components are split on UTF-8 `/` bytes, as the ZIP index does, so a combining
    /// mark after a slash cannot merge two components.
    static func normalize(_ decoded: String, relativeToFile base: String) -> String? {
        normalize(decoded, relativeTo: BaseDirectory(filePath: base))
    }

    static func normalize(_ decoded: String, relativeTo base: BaseDirectory) -> String? {
        guard base.isValid, decoded.utf8.first != 0x2F, isSafeText(decoded) else { return nil }
        let relComponents = components(decoded)
        var stack: [ArraySlice<UInt8>] = []
        stack.reserveCapacity(base.components.count + relComponents.count)
        for component in base.components {
            if component.isEmpty || component.elementsEqual([0x2E]) { continue }
            if component.elementsEqual([0x2E, 0x2E]) {
                guard !stack.isEmpty else { return nil }
                stack.removeLast()
            } else {
                stack.append(component)
            }
        }
        for component in relComponents {
            if component.isEmpty || component.elementsEqual([0x2E]) { continue }
            if component.elementsEqual([0x2E, 0x2E]) {
                guard !stack.isEmpty else { return nil }
                stack.removeLast()
            } else {
                stack.append(component)
            }
        }
        return String(decoding: Array(stack.joined(separator: [0x2F])), as: UTF8.self)
    }

    /// Byte-level path components; empty components are kept.
    static func components(_ path: String) -> [ArraySlice<UInt8>] {
        Array(path.utf8).split(separator: 0x2F, omittingEmptySubsequences: false)
    }

    private static func isSafeText(_ value: String) -> Bool {
        !value.utf8.contains { $0 == 0 || $0 == 0x5C || $0 == 0x3A }
    }

    private static func hex(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x41 + 10
        case 0x61...0x66: return byte - 0x61 + 10
        default: return nil
        }
    }
}

/// File entries of an open archive, addressed by archive path.
struct EPUBArchiveIndex: Sendable {
    let archive: any ArchiveReading
    private let files: [String: ArchiveEntry.ID]
    /// Case-folded path → real path. The ZIP reader rejects case-only collisions,
    /// so the fallback is unambiguous for books whose hrefs differ only in case.
    private let folded: [String: String]

    init(archive: any ArchiveReading) throws {
        let entries: [ArchiveEntry]
        do {
            entries = try archive.listEntries()
        } catch let error as ArchiveOpenError {
            throw EPUBError.archive(error)
        } catch let error as ArchiveReadError {
            throw EPUBError.read(error)
        }
        var files: [String: ArchiveEntry.ID] = [:]
        var folded: [String: String] = [:]
        files.reserveCapacity(entries.count)
        folded.reserveCapacity(entries.count)
        for entry in entries where entry.kind == .file {
            // ZipArchiveReader already rejects these; other ArchiveReading
            // implementations must not make lookups depend on entry order.
            let key = Self.foldedKey(entry.path)
            guard files[entry.path] == nil, folded[key] == nil else {
                throw EPUBError.archive(.duplicatePath(entry.path))
            }
            files[entry.path] = entry.id
            folded[key] = entry.path
        }
        self.archive = archive
        self.files = files
        self.folded = folded
    }

    /// The real archive path of a file entry.
    func existingPath(_ path: String) -> String? {
        if files[path] != nil { return path }
        return folded[Self.foldedKey(path)]
    }

    func declaredSize(_ path: String) -> UInt64? {
        files[path].flatMap { archive.declaredSize(id: $0) }
    }

    func read(_ path: String, maxBytes: UInt64) throws -> Data {
        guard let id = files[path] else { throw EPUBError.resourceNotFound(path) }
        do {
            return try archive.readEntry(id: id, maxOutputBytes: maxBytes)
        } catch ArchiveReadError.outputLimitExceeded(let limit) {
            throw EPUBError.resourceTooLarge(limit: limit)
        } catch let error as ArchiveReadError {
            throw EPUBError.read(error)
        }
    }

    static func foldedKey(_ path: String) -> String {
        if path.utf8.allSatisfy({ $0 < 0x80 }) { return path.lowercased() }
        return EPUBPath.components(path).map { archiveCaseKey(String(decoding: $0, as: UTF8.self)) }.joined(separator: "/")
    }

    /// The one read policy for reader-facing bytes (spine chapters, resources, cover):
    /// OCF metadata under `META-INF/`, the root `mimetype` file and obfuscated fonts are
    /// never served. Components are compared on UTF-8 `/` bytes, case-folded.
    static func refusesReading(_ path: String, obfuscatedFonts: Set<String>) -> Bool {
        if obfuscatedFonts.contains(path) { return true }
        let utf8 = path.utf8
        guard !utf8.isEmpty else { return false }
        let slash = utf8.firstIndex(of: 0x2F)
        let first = utf8[..<(slash ?? utf8.endIndex)]
        if first.allSatisfy({ $0 < 0x80 }) {
            if Self.asciiCaseInsensitiveEquals(first, "meta-inf") { return true }
            return slash == nil && Self.asciiCaseInsensitiveEquals(first, "mimetype")
        }
        let key = archiveCaseKey(String(decoding: first, as: UTF8.self)).utf8
        return key.elementsEqual("meta-inf".utf8) || (slash == nil && key.elementsEqual("mimetype".utf8))
    }

    private static func asciiCaseInsensitiveEquals(_ bytes: String.UTF8View.SubSequence, _ target: StaticString) -> Bool {
        guard bytes.count == target.utf8CodeUnitCount else { return false }
        return target.withUTF8Buffer { expected in
            var index = bytes.startIndex
            for i in 0..<expected.count {
                var byte = bytes[index]
                if byte >= 0x41, byte <= 0x5A { byte += 0x20 }
                if byte != expected[i] { return false }
                bytes.formIndex(after: &index)
            }
            return true
        }
    }
}
