import Foundation

// PDFKit needs UTF-16 coordinates in the original page text, not the folded text.
public struct PDFSearchMatcher: Sendable {
    public struct Result: Sendable, Equatable {
        public let ranges: [NSRange]
        public let isTruncated: Bool
    }

    private let pattern: FoldedPattern

    public init(query: String) throws {
        try Task.checkCancellation()
        let folded = query.allSatisfy(\.isWhitespace) ? "" : PDFNormalizationProfile.foldQuery(query)
        pattern = try FoldedPattern(folded: folded)
    }

    public func matches(in page: String, maxResults: Int = TextSearchEngine.defaultMaxResults) throws -> Result {
        try Task.checkCancellation()
        guard pattern.count > 0 else { return Result(ranges: [], isTruncated: false) }

        let limit = max(0, maxResults)
        var ranges: [NSRange] = []
        var scan = pattern
        var boundary = NormalizationBoundary()
        var unit = String()
        var unitStart = 0
        var offset = 0

        func closeUnit() throws -> Bool {
            defer { unit.removeAll(keepingCapacity: true) }
            guard !unit.isEmpty else { return false }
            let folded = PDFNormalizationProfile.fold(unit).unicodeScalars
            var index = folded.startIndex
            var first = true
            var count = 0
            while index < folded.endIndex {
                if count.isMultiple(of: 1024) { try Task.checkCancellation() }
                let next = folded.index(after: index)
                if let start = scan.append(folded[index].value, sourceStart: first ? unitStart : nil,
                                           canEndMatch: next == folded.endIndex) {
                    if ranges.count == limit { return true }
                    ranges.append(NSRange(location: start, length: offset - start))
                }
                first = false
                count += 1
                index = next
            }
            return false
        }

        for (index, scalar) in page.unicodeScalars.enumerated() {
            if index.isMultiple(of: 1024) { try Task.checkCancellation() }
            let widthFolded = PDFNormalizationProfile.foldWidth(of: scalar)
            if boundary.startsUnit(widthFolded) {
                if try closeUnit() { return Result(ranges: ranges, isTruncated: true) }
                unitStart = offset
            }
            unit.unicodeScalars.append(widthFolded)
            offset += scalar.value > 0xFFFF ? 2 : 1
        }
        let truncated = try closeUnit()
        return Result(ranges: ranges, isTruncated: truncated)
    }

}

private enum PDFNormalizationProfile {
    static func foldQuery(_ text: String) -> String {
        fold(String(String.UnicodeScalarView(text.unicodeScalars.map(foldWidth(of:)))))
    }

    static func fold(_ text: String) -> String {
        if text.utf8.count == 1, let ascii = text.utf8.first, ascii < 0x80 {
            return String(Unicode.Scalar((0x41...0x5A).contains(ascii) ? ascii + 0x20 : ascii))
        }
        return canonicalFold(text)
            .folding(options: .diacriticInsensitive, locale: textSearchLocale)
            .decomposedStringWithCanonicalMapping
    }

    static func foldWidth(of scalar: Unicode.Scalar) -> Unicode.Scalar {
        // Fold width before finding boundaries so halfwidth kana and their voice marks stay together.
        guard scalar.value == 0x3000 || (0xFF00...0xFFEF).contains(scalar.value) else { return scalar }
        return String(scalar).folding(options: .widthInsensitive, locale: textSearchLocale)
            .unicodeScalars.first ?? scalar
    }
}
