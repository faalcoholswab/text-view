enum TextLineBreak {
    static let lineSeparator: UInt16 = 0x2028
    static let paragraphSeparator: UInt16 = 0x2029

    static func contains(_ unit: UInt16) -> Bool {
        unit == 0x0A || unit == 0x0D || unit == lineSeparator || unit == paragraphSeparator
    }

    static func isCRLF(_ first: UInt16, _ second: UInt16?) -> Bool { first == 0x0D && second == 0x0A }

    static func endsLine(_ unit: UInt16, followedBy next: @autoclosure () -> UInt16?) -> Bool {
        contains(unit) && (unit != 0x0D || !isCRLF(unit, next()))
    }

    static func width(endingAt end: Int, in units: [UInt16], from start: Int) -> Int {
        guard end > start, contains(units[end - 1]) else { return 0 }
        return end - start > 1 && isCRLF(units[end - 2], units[end - 1]) ? 2 : 1
    }
}

public struct TextLineStart: Sendable, Hashable {
    /// Absolute file offset of the line's first byte.
    public let byteOffset: UInt64
    /// Offset of the same position in `TextChunk.text.utf16`.
    public let utf16Offset: Int

    static func collect(
        in bytes: ArraySlice<UInt8>, decoded text: String, encoding: TextEncodingKind, startingAt start: UInt64
    ) -> [TextLineStart] {
        let width: Int
        let littleEndian: Bool
        switch encoding {
        case .utf8, .cp949, .shiftJIS, .eucJP, .gb18030, .big5, .windows1252: (width, littleEndian) = (1, true)
        case .utf16LE: (width, littleEndian) = (2, true)
        case .utf16BE: (width, littleEndian) = (2, false)
        case .utf32LE: (width, littleEndian) = (4, true)
        case .utf32BE: (width, littleEndian) = (4, false)
        }
        let completeEnd = bytes.endIndex - bytes.count % width
        func unit(at index: Int) -> (value: UInt16, width: Int) {
            if width == 1 {
                let lead = bytes[index]
                if encoding == .utf8, lead == 0xE2, completeEnd - index >= 3, bytes[index + 1] == 0x80 {
                    switch bytes[index + 2] {
                    case 0xA8: return (TextLineBreak.lineSeparator, 3)
                    case 0xA9: return (TextLineBreak.paragraphSeparator, 3)
                    default: break
                    }
                }
                if encoding == .gb18030, lead >= 0x80 {
                    let size = TextBoundaries.legacy(.gb18030, in: bytes, at: index).width
                    // Scan on GB18030 boundaries: the suffix of a four-byte unit
                    // plus the prefix of the next can look like a separator.
                    if size == 4, let scalar = LegacyTextMappings.bundled?.scalar(
                        in: bytes, at: index, width: size, encoding: .gb18030
                    ) {
                        return (UInt16(exactly: scalar.value) ?? 0, size)
                    }
                    return (0, size)
                }
                return (UInt16(lead), 1)
            }
            var value: UInt32 = 0
            for k in 0..<width {
                value |= UInt32(bytes[index + (littleEndian ? k : width - 1 - k)]) << (8 * UInt32(k))
            }
            return (UInt16(exactly: value) ?? 0, width)
        }
        // Use code units because Swift treats CRLF as one Character. Walk the decoded
        // units lazily alongside the raw scan so no intermediate arrays are built.
        var decoded = text.utf16.makeIterator()
        var decodedLookahead = decoded.next()
        var decodedOffset = 0
        func nextDecodedBreak() -> Int? {
            while let value = decodedLookahead {
                decodedOffset += 1
                decodedLookahead = decoded.next()
                if TextLineBreak.endsLine(value, followedBy: decodedLookahead) { return decodedOffset }
            }
            return nil
        }

        // Raw breaks map 1:1, in order, to decoded breaks. Lossy replacement
        // never consumes a separator; CRLF counts once within a chunk.
        var starts = [TextLineStart(byteOffset: start, utf16Offset: 0)]
        var index = bytes.startIndex
        while index < completeEnd {
            let raw = unit(at: index)
            let next = index + raw.width
            if TextLineBreak.endsLine(raw.value, followedBy: next < completeEnd ? unit(at: next).value : nil) {
                guard let utf16Offset = nextDecodedBreak() else { break }
                if next < bytes.endIndex {
                    starts.append(TextLineStart(byteOffset: start + UInt64(next - bytes.startIndex), utf16Offset: utf16Offset))
                }
            }
            index = next
        }
        return starts
    }
}
