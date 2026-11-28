import Foundation

/// Canonical path keys for hierarchical backends (WebDAV, SMB): a percent-encoded absolute path whose
/// segments are decoded and re-encoded with only unreserved characters left bare, so the same name always
/// yields the same key. Directory keys end with "/".
enum RemotePath {
    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    /// Decoded segments of a percent-encoded path; nil when a segment is not valid UTF-8 percent-encoding or
    /// would be unsafe as a name (`.`, `..`, embedded `/`, NUL). Empty segments are dropped.
    static func segments(percentEncodedPath path: String) -> [String]? {
        var result: [String] = []
        for raw in path.split(separator: "/", omittingEmptySubsequences: true) {
            guard let decoded = raw.removingPercentEncoding, isSafeName(decoded) else { return nil }
            result.append(decoded)
        }
        return result
    }

    static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.unicodeScalars.contains("\u{0}")
    }

    /// Whether `segments` starts with `prefix`, comparing UTF-8 bytes. `String` equality treats canonically
    /// equivalent spellings (NFC `é` and NFD `e`+U+0301) as equal although they are different paths.
    static func hasPrefix(_ segments: [String], _ prefix: [String]) -> Bool {
        prefix.count <= segments.count && zip(segments, prefix).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
    }

    static func isSame(_ lhs: [String], _ rhs: [String]) -> Bool {
        lhs.count == rhs.count && hasPrefix(lhs, rhs)
    }

    static func encode(_ segment: String) -> String {
        // Every Swift string is valid Unicode, so encoding with an explicit allowed set cannot fail.
        segment.addingPercentEncoding(withAllowedCharacters: unreserved) ?? segment
    }

    static func key(_ segments: [String], isDirectory: Bool) -> String {
        let joined = "/" + segments.map(encode).joined(separator: "/")
        return isDirectory && !segments.isEmpty ? joined + "/" : joined
    }

    /// Lowercased extension without the dot; nil when there is none (or the name starts with the only dot).
    static func fileExtension(of name: String) -> String? {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return nil }
        let ext = name[name.index(after: dot)...]
        return ext.isEmpty ? nil : ext.lowercased()
    }

    /// Directories first, then names compared numerically and case-insensitively, then keys for a total order.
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
