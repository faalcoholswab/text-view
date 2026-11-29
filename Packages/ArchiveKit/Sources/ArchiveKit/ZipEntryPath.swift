struct ZipEntryPath {
    let value: String
    let kind: ArchiveEntry.Kind
    let collisionKey: [String]
    let needsCP437CollisionKey: Bool
    let isIgnored: Bool
    let usesUnicodeOverride: Bool

    init(name: ArraySlice<UInt8>, flags: UInt16, unicodePath: ArraySlice<UInt8>?, host: UInt8, attributes: UInt32) throws {
        let rawUTF8 = Self.decodeUTF8(name)
        let rawPath: String
        if let rawUTF8 {
            rawPath = rawUTF8
        } else if flags & 0x0800 != 0 {
            throw ArchiveOpenError.corruptedArchive
        } else {
            rawPath = zipDecodeCP437(name)
        }
        let rawComponents = try ArchiveEntrySecurity.components(of: rawPath)
        let path: String
        let components: [String]
        let decodedOverride = unicodePath.flatMap { Self.decodeUTF8($0) }
        usesUnicodeOverride = decodedOverride != nil
        if let decoded = decodedOverride {
            path = decoded
            components = try ArchiveEntrySecurity.components(of: path)
            needsCP437CollisionKey = false
        } else {
            path = rawPath
            components = rawComponents
            // Keep unflagged UTF-8 for display and sorting, but check both readings
            // for collisions when no encoding is definitive. ASCII needs only one key.
            needsCP437CollisionKey = flags & 0x0800 == 0 && rawUTF8 != nil && name.contains { $0 >= 0x80 }
        }
        let directory = path.utf8.last == 0x2f || attributes & 0x10 != 0
        let unixType = (host == 3 || host == 19) ? (attributes >> 16) & 0xf000 : 0
        switch unixType {
        case 0: kind = directory ? .directory : .file  // Some writers set only Unix permissions.
        case 0x4000: kind = .directory
        case 0x8000:
            guard !directory else { throw ArchiveOpenError.corruptedArchive }
            kind = .file
        case 0xa000: kind = .symlink
        default: kind = .other
        }
        try ArchiveEntrySecurity.validateKind(kind, path: path)
        value = path
        collisionKey = components.map(archiveCaseKey)
        let directories = kind == .directory ? components[...] : components.dropLast()
        isIgnored = directories.contains("__MACOSX") ||
            (kind == .file && (components.last == ".DS_Store" || components.last?.utf8.starts(with: [0x2e, 0x5f]) == true))
    }

    static func cp437CollisionKey(for name: ArraySlice<UInt8>) throws -> [String] {
        try ArchiveEntrySecurity.components(of: zipDecodeCP437(name)).map(archiveCaseKey)
    }

    static func unicodeOverride(
        for name: ArraySlice<UInt8>, flags: UInt16, field: ArraySlice<UInt8>?
    ) -> ArraySlice<UInt8>? {
        // Bit 11 is authoritative. Otherwise honor a valid Unicode Path
        // override before using the raw name, which some tools write as UTF-8
        // without setting the flag. Only invalid unflagged UTF-8 falls back to CP437.
        guard flags & 0x0800 == 0, let field, field.count >= 5, field.first == 1,
              name.withUnsafeBufferPointer({ zipCRC32(0, $0) }) == field.zipUInt32(at: 1) else {
            return nil
        }
        return field.dropFirst(5)
    }

    static func decodeUTF8(_ bytes: some Collection<UInt8>) -> String? {
        let decoded = String(decoding: bytes, as: UTF8.self)
        return decoded.utf8.elementsEqual(bytes) ? decoded : nil
    }

}
