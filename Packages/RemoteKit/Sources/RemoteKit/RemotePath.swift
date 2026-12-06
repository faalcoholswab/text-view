import Foundation

enum RemotePath {
    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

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
