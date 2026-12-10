import Foundation

public enum ReaderJumpTargetKind: Equatable, Hashable, Sendable {
    case page(total: Int)
    case chapter(total: Int)
    case percent
}

public enum ReaderJumpTargetResult: Equatable, Hashable, Sendable {
    case index(Int)
    case fraction(Double)
}

public enum ReaderJumpTargetParser {
    public static func parse(_ raw: String, allowing kinds: [ReaderJumpTargetKind]) -> ReaderJumpTargetResult? {
        let text = raw.folding(options: .widthInsensitive, locale: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !kinds.isEmpty else { return nil }

        let allowsPercent = kinds.contains(.percent)
        if text.last == "%" {
            guard allowsPercent else { return nil }
            return parsePercent(text.dropLast().trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if kinds.allSatisfy({ $0 == .percent }) {
            return parsePercent(text)
        }

        let suffix = text.last
        let hasPageSuffix = suffix == "쪽" || suffix == "p" || suffix == "P"
        let hasChapterPrefix = text.first == "제"
        let hasChapterSuffix = suffix == "장" || suffix == "화"
        let hasChapterAffix = hasChapterPrefix || hasChapterSuffix
        var number = text[...]
        if hasChapterPrefix { number = number.dropFirst() }
        if hasPageSuffix || hasChapterSuffix { number = number.dropLast() }

        guard let oneBased = parseInteger(number.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            guard allowsPercent, !hasPageSuffix, !hasChapterAffix,
                  text.contains(".") || text.contains(",") else { return nil }
            return parsePercent(text)
        }
        guard oneBased > 0 else { return nil }
        let inRange = kinds.contains { kind in
            switch kind {
            case let .page(total): return !hasChapterAffix && oneBased <= total
            case let .chapter(total): return !hasPageSuffix && oneBased <= total
            case .percent: return false
            }
        }
        return inRange ? .index(oneBased - 1) : nil
    }

    private static func parseInteger(_ text: String) -> Int? {
        let groups = text.split(separator: ",", omittingEmptySubsequences: false)
        guard let first = groups.first, isASCIIDigits(first) else { return nil }
        if groups.count == 1 { return Int(first) }
        guard first.count <= 3, first.first != "0",
              groups.dropFirst().allSatisfy({ $0.count == 3 && isASCIIDigits($0) }) else { return nil }
        return Int(groups.joined())
    }

    private static func parsePercent(_ text: String) -> ReaderJumpTargetResult? {
        let parts = text.split(omittingEmptySubsequences: false) { $0 == "." || $0 == "," }
        guard parts.count <= 2, let whole = parts.first,
              whole.isEmpty || isASCIIDigits(whole) else { return nil }
        if parts.count == 2 {
            let decimals = parts[1]
            guard isASCIIDigits(decimals) else { return nil }
            if Int(whole) == 100, decimals.contains(where: { $0 != "0" }) { return nil }
        }
        guard let percent = Double(parts.joined(separator: ".")), (0...100).contains(percent) else { return nil }
        return .fraction(percent / 100)
    }

    private static func isASCIIDigits(_ text: Substring) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { (48...57).contains($0) }
    }
}
