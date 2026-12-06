import Foundation

enum RemotePath {
    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    static func segments(percentEncodedPath path: String) -> [String]? {
        var result: [String] = []
        for raw in path.split(separator: "/", omittingEmptySubsequences: true) {
            guard let decoded = printableDecoding(raw) ?? raw.removingPercentEncoding, isSafeName(decoded) else {
                return nil
            }
            result.append(decoded)
        }
        return result
    }

    // Foundation drops a leading U+FEFF, so only printable ASCII and Hangul results may bypass it.
    static func printableDecoding(_ raw: Substring) -> String? {
        let source = raw.utf8
        var bytes: [UInt8] = []
        bytes.reserveCapacity(source.count)
        var index = source.startIndex
        while index < source.endIndex {
            let byte = source[index]
            source.formIndex(after: &index)
            guard byte == 0x25 else {
                bytes.append(byte)
                continue
            }
            guard index < source.endIndex, let high = hexValue(source[index]) else { return nil }
            source.formIndex(after: &index)
            guard index < source.endIndex, let low = hexValue(source[index]) else { return nil }
            source.formIndex(after: &index)
            bytes.append(high << 4 | low)
        }
        let decoded = String(decoding: bytes, as: UTF8.self)
        guard decoded.unicodeScalars.allSatisfy({ (0x20..<0x7F).contains($0.value) || (0xAC00...0xD7A3).contains($0.value) })
        else { return nil }
        return decoded
    }

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return byte - 0x30
        case 0x41...0x46: return byte - 0x37
        case 0x61...0x66: return byte - 0x57
        default: return nil
        }
    }

    static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.unicodeScalars.contains("\u{0}")
    }

    // Swift String equality equates NFC and NFD spellings, but they can name different remote paths.
    static func hasPrefix(_ segments: [String], _ prefix: [String]) -> Bool {
        prefix.count <= segments.count && zip(segments, prefix).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
    }

    static func isSame(_ lhs: [String], _ rhs: [String]) -> Bool {
        lhs.count == rhs.count && hasPrefix(lhs, rhs)
    }

    static func encode(_ segment: String) -> String {
        segment.addingPercentEncoding(withAllowedCharacters: unreserved) ?? segment
    }

    static func key(_ segments: [String], isDirectory: Bool) -> String {
        let joined = "/" + segments.map(encode).joined(separator: "/")
        return isDirectory && !segments.isEmpty ? joined + "/" : joined
    }

    static func fileExtension(of name: String) -> String? {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return nil }
        let ext = name[name.index(after: dot)...]
        return ext.isEmpty ? nil : ext.lowercased()
    }

    static func sorted(_ items: [RemoteItem]) -> [RemoteItem] {
        items.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            switch lhs.name.compare(rhs.name, options: [.caseInsensitive, .numeric]) {
            case .orderedAscending: return true
            case .orderedDescending: return false
            case .orderedSame: return lhs.id.key < rhs.id.key
            }
        }
    }
}
