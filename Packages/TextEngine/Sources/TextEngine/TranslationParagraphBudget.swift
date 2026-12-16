public enum TranslationParagraphBudget {
    public static func slice(_ paragraphs: [String], from progress: Double, maxCharacters: Int) -> [String] {
        let lengths = paragraphs.map(\.count)
        let position = Double(lengths.reduce(0, +)) * min(max(progress.isFinite ? progress : 0, 0), 1)
        var seen = 0
        for (index, length) in lengths.enumerated() {
            if Double(seen + length) > position {
                return slice(
                    paragraphs[index...], maxCharacters: maxCharacters,
                    firstParagraphOffset: Int(position) - seen - maxCharacters / 2
                )
            }
            seen += length
        }
        guard let last = lengths.last else { return [] }
        return slice(paragraphs.suffix(1), maxCharacters: maxCharacters, firstParagraphOffset: last - maxCharacters)
    }

    public static func slice(
        _ paragraphs: some Sequence<String>, maxCharacters: Int, firstParagraphOffset: Int = 0
    ) -> [String] {
        guard maxCharacters > 0 else { return [] }
        var remaining = maxCharacters
        var result: [String] = []
        for (index, paragraph) in paragraphs.enumerated() {
            let length = paragraph.count
            if length > maxCharacters {
                let offset = index == 0 ? min(max(firstParagraphOffset, 0), length) : 0
                guard offset < length else { continue }
                let slice = paragraph.dropFirst(offset).prefix(remaining)
                result.append(String(slice))
                remaining -= slice.count
            } else {
                result.append(paragraph)
                remaining -= length
            }
            if remaining <= 0 { break }
        }
        return result
    }
}
