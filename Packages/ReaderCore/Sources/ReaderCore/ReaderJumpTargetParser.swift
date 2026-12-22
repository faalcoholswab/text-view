import Foundation

public enum ReaderJumpTargetParser {
    /// Reads a one-based page number and returns its zero-based index.
    public static func page(from raw: String, total: Int) -> Int? {
        var text = raw.folding(options: .widthInsensitive, locale: nil).trimmingCharacters(in: .whitespacesAndNewlines)
        if let suffix = text.last, "쪽pP".contains(suffix) {
            text = text.dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let oneBased = parseInteger(text), oneBased > 0, oneBased <= total else { return nil }
        return oneBased - 1
    }

    private static func parseInteger(_ text: String) -> Int? {
        let groups = text.split(separator: ",", omittingEmptySubsequences: false)
        guard let first = groups.first, isASCIIDigits(first) else { return nil }
        if groups.count == 1 { return Int(first) }
        guard first.count <= 3, first.first != "0",
              groups.dropFirst().allSatisfy({ $0.count == 3 && isASCIIDigits($0) }) else { return nil }
        return Int(groups.joined())
    }

    private static func isASCIIDigits(_ text: Substring) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { (48...57).contains($0) }
    }
}
