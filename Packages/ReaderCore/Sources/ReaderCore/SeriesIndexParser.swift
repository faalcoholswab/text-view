import Foundation
import RegexBuilder

public enum SeriesIndexParser {
    /// Prefer the entire localized number. A decimal keyboard may also supply the other separator.
    public static func parse(_ input: String, locale: Locale) -> Double? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let normalized = text
            .replacingOccurrences(of: locale.decimalSeparator ?? ".", with: ".")
            .replacingOccurrences(of: ",", with: ".")
        guard let number = text.wholeMatch(of: .localizedDouble(locale: locale))?.output ?? Double(normalized),
              number.isFinite, number >= 0 else { return nil }
        return number
    }
}
