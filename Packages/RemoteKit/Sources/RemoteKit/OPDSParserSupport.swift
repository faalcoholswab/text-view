import Foundation

extension OPDSParser {
    static let maxEntries = 10_000
    static let untitled = "제목 없음"
    private static let acquisitionRelation = "http://opds-spec.org/acquisition"
    private static let formatOrder = ["epub", "pdf", "cbz", "zip", "txt", "md", "html"]
    private static let unreserved = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    static func nonempty(_ string: String?) -> String? {
        guard let value = string?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    static func normalizedMediaType(_ string: String) -> String {
        (string.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func isAcquisitionRelation(_ relation: Substring) -> Bool {
        relation == acquisitionRelation || relation.hasPrefix(acquisitionRelation + "/")
    }

    static func isImportableRelation(_ relation: Substring) -> Bool {
        relation == acquisitionRelation || relation == acquisitionRelation + "/open-access" ||
            relation == acquisitionRelation + "/sample"
    }

    static func acquisition(url: URL, type: String, length: UInt64?) -> OPDSAcquisition? {
        let mediaType = normalizedMediaType(type)
        guard let ext = fileExtension(forMediaType: mediaType) else { return nil }
        return OPDSAcquisition(url: url, mediaType: mediaType, fileExtension: ext, byteCount: length)
    }

    static func preferredAcquisitions(_ links: [OPDSAcquisition]) -> [OPDSAcquisition] {
        let byFormat = Dictionary(grouping: links, by: \.fileExtension)
        var seen: Set<URL> = []
        return formatOrder.flatMap { ext in (byFormat[ext] ?? []).filter { seen.insert($0.url).inserted } }
    }

    static func resolvedURL(_ href: String, baseURL: URL) -> URL? {
        guard let href = nonempty(href), !href.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F || $0 == 0x5C }),
              let url = URL(string: href, relativeTo: baseURL)?.absoluteURL,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host, !host.isEmpty,
              !host.utf8.contains(where: { $0 <= 0x20 || $0 == 0x7F || "/\\?#@%".utf8.contains($0) }),
              parts.percentEncodedUser == nil, parts.percentEncodedPassword == nil
        else { return nil }
        return url
    }

    public static func searchURL(template: String, query: String, baseURL: URL) throws -> URL {
        guard query.utf8.count <= maxFeedBytes, let escaped = query.addingPercentEncoding(withAllowedCharacters: unreserved),
              let expansion = expandTemplate(template, escapedQuery: escaped),
              let url = resolvedURL(expansion.href, baseURL: baseURL)
        else { throw RemoteLibraryError.invalidResponse }
        return url
    }

    static func absoluteTemplate(_ href: String, baseURL: URL) -> String? {
        guard let template = nonempty(href), let open = template.utf8.firstIndex(of: 0x7B),
              let probe = expandTemplate(template, escapedQuery: "opds"), probe.substituted,
              resolvedURL(probe.href, baseURL: baseURL) != nil
        else { return nil }
        // Give Foundation a literal anchor so it resolves the prefix but never encodes the braces.
        // An RFC 6570 query expansion with no path must resolve against the current document.
        let marker = "opds-template-anchor"
        let prefix = String(decoding: template.utf8[..<open], as: UTF8.self)
        let suffix = String(decoding: template.utf8[open...], as: UTF8.self)
        let startsQuery = probe.href.utf8.dropFirst(prefix.utf8.count).first == 0x3F
        let anchor = startsQuery ? "?" + marker : marker
        guard let url = resolvedURL(prefix + anchor, baseURL: baseURL),
              url.absoluteString.hasSuffix(anchor), url.host?.contains(marker) != true
        else { return nil }
        return String(url.absoluteString.dropLast(anchor.count)) + suffix
    }

    private static let openSearchTerm = #/\{searchTerms\??\}/#

    static func containsOpenSearchTerm(_ template: String) -> Bool {
        template.firstMatch(of: openSearchTerm) != nil
    }

    private static func expandTemplate(_ template: String, escapedQuery: String) -> (href: String, substituted: Bool)? {
        let isOpenSearch = containsOpenSearchTerm(template)
        let source = template.utf8
        var index = source.startIndex
        var output: [UInt8] = []
        var querySeparator: Int?
        var valueStart: Int?
        var inFragment = false
        var substituted = false

        while index < source.endIndex {
            let byte = source[index]
            source.formIndex(after: &index)
            if byte == 0x7D { return nil }
            if byte != 0x7B {
                switch byte {
                case 0x23: inFragment = true; querySeparator = nil    // #
                case 0x3F where !inFragment && querySeparator == nil, // ?
                     0x26 where querySeparator != nil:                // &
                    querySeparator = output.count
                    valueStart = nil
                case 0x3D where querySeparator != nil && valueStart == nil: valueStart = output.count + 1
                default: break
                }
                output.append(byte)
                continue
            }

            let start = index
            while index < source.endIndex, source[index] != 0x7D {
                if source[index] == 0x7B { return nil }
                source.formIndex(after: &index)
            }
            guard index < source.endIndex else { return nil }
            let expression = String(decoding: source[start..<index], as: UTF8.self)
            source.formIndex(after: &index)
            let isQuery = isOpenSearch ? "{\(expression)}".wholeMatch(of: openSearchTerm) != nil : expression == "query"
            if isQuery {
                guard escapedQuery.utf8.count <= maxFeedBytes - output.count else { return nil }
                output.append(contentsOf: escapedQuery.utf8)
                substituted = true
            } else if !isOpenSearch {
                // Undefined RFC 6570 variables expand to nothing, not to OpenSearch defaults.
                guard let op = expression.utf8.first, op == 0x3F || op == 0x26,
                      expression.dropFirst().split(separator: ",").contains("query") else { continue }
                guard escapedQuery.utf8.count <= maxFeedBytes - output.count - 7 else { return nil }
                output.append(op)
                output.append(contentsOf: "query=".utf8)
                output.append(contentsOf: escapedQuery.utf8)
                substituted = true
            } else if expression.hasSuffix("?") {
                // Omit unsupported OpenSearch parameters when the placeholder is their entire value.
                guard let separator = querySeparator, valueStart == output.count,
                      index == source.endIndex || source[index] == 0x26 || source[index] == 0x23 else { continue }
                if output[separator] == 0x3F, index < source.endIndex, source[index] == 0x26 {
                    output.removeLast(output.count - separator - 1)
                    source.formIndex(after: &index)
                } else {
                    output.removeLast(output.count - separator)
                    querySeparator = output.lastIndex(of: 0x3F)
                }
                valueStart = nil
            } else if let defaultValue = openSearchDefault(expression) {
                output.append(contentsOf: defaultValue.utf8)
            } else {
                return nil
            }
        }
        guard output.count <= maxFeedBytes else { return nil }
        return (String(decoding: output, as: UTF8.self), substituted)
    }

    private static func openSearchDefault(_ expression: String) -> String? {
        switch expression {
        case "startPage", "startIndex": return "1"
        case "language": return "*"
        case "inputEncoding", "outputEncoding": return "UTF-8"
        default: return nil
        }
    }

    private static let htmlBreaks: Set<String> = [
        "br", "p", "div", "li", "ol", "ul", "blockquote", "hr", "tr", "td", "h1", "h2", "h3", "h4", "h5", "h6"
    ]

    static func plainSummary(_ string: String?, isHTML: Bool = false) -> String? {
        guard let string else { return nil }
        var index = string.startIndex
        var summary = ""
        var length = 0
        var space = false
        while index < string.endIndex, length < 500 {
            let character = string[index]
            string.formIndex(after: &index)
            if isHTML, character == "<", let tag = skipHTMLTag(string, from: &index) {
                space = space || htmlBreaks.contains(tag)
                continue
            }
            if character.isWhitespace {
                space = true
                continue
            }
            if space, length > 0 {
                if length == 499 { break }
                summary.append(" ")
                length += 1
            }
            summary.append(character)
            length += 1
            space = false
        }
        return summary.isEmpty ? nil : summary
    }

    /// Discard HTML markup from a text construct without rendering it or resolving resources.
    private static func skipHTMLTag(_ string: String, from index: inout String.Index) -> String? {
        if string[index...].hasPrefix("!--") {
            index = string.range(of: "-->", range: index..<string.endIndex)?.upperBound ?? string.endIndex
            return ""
        }
        var cursor = index
        if cursor < string.endIndex, string[cursor] == "/" { string.formIndex(after: &cursor) }
        let start = cursor
        while cursor < string.endIndex, let byte = string[cursor].asciiValue,
              (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte) || (cursor > start && (0x30...0x39).contains(byte)) {
            string.formIndex(after: &cursor)
        }
        guard cursor > start else { return nil }
        let name = string[start..<cursor].prefix(12).lowercased()
        var quote: Character?
        while cursor < string.endIndex {
            let character = string[cursor]
            if character == "<", quote == nil { index = cursor; return "" }
            string.formIndex(after: &cursor)
            if let open = quote {
                if character == open { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == ">" {
                index = cursor
                return name
            }
        }
        index = cursor
        return ""
    }
}
