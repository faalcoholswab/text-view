import TextEngine

struct SourceTextAnchor: Identifiable, Sendable {
    let id: UInt64
    let text: String
}

enum SourceTextAnchors {
    static func read(_ chunks: [TextChunk]) throws -> [SourceTextAnchor] {
        var anchors: [SourceTextAnchor] = []
        var previousEndedWithCR = false
        for chunk in chunks {
            try Task.checkCancellation()
            guard !chunk.text.isEmpty else { continue }
            let units = Array(chunk.text.utf16)
            let starts = chunk.lineStarts
            let splitCRLF = previousEndedWithCR && units.first == 10
            previousEndedWithCR = units.last == 13
            for (line, start) in starts.enumerated() where start.utf16Offset < units.count {
                let offset = start.utf16Offset
                if offset == 0, splitCRLF { continue }
                var end = line + 1 < starts.count ? starts[line + 1].utf16Offset : units.count
                if end > offset, units[end - 1] == 10 { end -= 1 }
                if end > offset, units[end - 1] == 13 { end -= 1 }
                anchors.append(SourceTextAnchor(
                    id: start.byteOffset, text: String(decoding: units[offset..<end], as: UTF16.self)
                ))
            }
        }
        return anchors
    }
}
