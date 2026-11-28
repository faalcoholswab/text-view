import Foundation

enum TextDecoder {
    static func decode(_ bytes: ArraySlice<UInt8>, as encoding: TextEncodingKind) throws -> String {
        switch encoding {
        case .utf8:
            return String(decoding: bytes, as: UTF8.self)
        case .utf16LE, .utf16BE:
            let units = stride(from: bytes.startIndex, to: bytes.endIndex - bytes.count % 2, by: 2).map {
                TextBoundaries.utf16Unit(bytes, at: $0, littleEndian: encoding == .utf16LE)
            }
            let text = String(decoding: units, as: UTF16.self)
            return bytes.count % 2 == 0 ? text : text + "\u{FFFD}"
        case .utf32LE, .utf32BE:
            var text = ""
            for i in stride(from: bytes.startIndex, to: bytes.endIndex - bytes.count % 4, by: 4) {
                var value: UInt32 = 0
                for j in 0..<4 {
                    let byte = encoding == .utf32LE ? bytes[i + 3 - j] : bytes[i + j]
                    value = (value << 8) | UInt32(byte)
                }
                text.unicodeScalars.append(Unicode.Scalar(value) ?? "\u{FFFD}")
            }
            if bytes.count % 4 != 0 { text += "\u{FFFD}" }
            return text
        case .windows1252:
            var text = ""
            for byte in bytes {
                text.unicodeScalars.append((0x80...0x9F).contains(byte)
                    ? windows1252C1[Int(byte - 0x80)] : Unicode.Scalar(byte))
            }
            return text
        case .cp949, .shiftJIS, .eucJP, .gb18030, .big5:
            return try decodeLegacy(bytes, as: encoding)
        }
    }

    private static let windows1252C1 = Array(
        "€�‚ƒ„…†‡ˆ‰Š‹Œ�Ž��‘’“”•–—˜™š›œ�žŸ".unicodeScalars
    )

    private static func decodeLegacy(_ bytes: ArraySlice<UInt8>, as encoding: TextEncodingKind) throws -> String {
        guard !bytes.isEmpty else { return "" }
        guard let mappings = LegacyTextMappings.bundled else {
            throw TextLoadingError.decoderUnavailable(encoding)
        }
        var text = ""
        var index = bytes.startIndex
        while index < bytes.endIndex {
            let step = TextBoundaries.legacy(encoding, in: bytes, at: index)
            let scalar = step.invalid ? nil : mappings.scalar(in: bytes, at: index, width: step.width, encoding: encoding)
            text.unicodeScalars.append(scalar ?? "\u{FFFD}")
            index += step.width
        }
        return text
    }
}
