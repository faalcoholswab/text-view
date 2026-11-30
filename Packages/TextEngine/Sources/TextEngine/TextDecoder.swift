import Foundation

enum TextDecoder {
    static func decode(_ bytes: ArraySlice<UInt8>, as encoding: TextEncodingKind) throws -> String {
        switch encoding {
        case .utf8:
            return String(decoding: bytes, as: UTF8.self)
        case .utf16LE, .utf16BE:
            let littleEndian = encoding == .utf16LE
            let units = stride(from: bytes.startIndex, to: bytes.endIndex - bytes.count % 2, by: 2).map {
                TextBoundaries.utf16Unit(bytes, at: $0, littleEndian: littleEndian)
            }
            let text = TextUnits.string(units)
            return bytes.count % 2 == 0 ? text : text + "\u{FFFD}"
        case .utf32LE, .utf32BE:
            let littleEndian = encoding == .utf32LE
            return utf8String(bytes, maximumUTF8PerByte: 1) { bytes, i, end in
                guard end - i >= 4 else { return (0xFFFD, end - i) }
                var value: UInt32 = 0
                for j in 0..<4 {
                    let byte = littleEndian ? bytes[i + 3 - j] : bytes[i + j]
                    value = (value << 8) | UInt32(byte)
                }
                return (Unicode.Scalar(value)?.value ?? 0xFFFD, 4)
            }
        case .windows1252:
            return utf8String(bytes, maximumUTF8PerByte: 3) { bytes, i, _ in
                let byte = bytes[i]
                return ((0x80...0x9F).contains(byte) ? windows1252C1[Int(byte - 0x80)].value : UInt32(byte), 1)
            }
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
        switch encoding {
        case .cp949: return bytes.withUnsafeBufferPointer { mappings.decodePairs($0, big5: false) }
        case .big5: return bytes.withUnsafeBufferPointer { mappings.decodePairs($0, big5: true) }
        default: break
        }
        return bytes.withUnsafeBufferPointer { source in
            // A unit of one to four bytes decodes to at most three UTF-8 bytes per source byte.
            String(unsafeUninitializedCapacity: source.count * 3) { out in
                var o = 0
                var index = 0
                while index < source.count {
                    let lead = source[index]
                    if lead < 0x80 {
                        out[o] = lead
                        o += 1
                        index += 1
                        continue
                    }
                    let step = TextBoundaries.legacy(encoding, in: source, at: index)
                    let scalar = step.invalid ? nil : mappings.scalar(in: source, at: index, width: step.width, encoding: encoding)
                    o += UTF8Output.write(scalar?.value ?? 0xFFFD, to: out, at: o)
                    index += step.width
                }
                return o
            }
        }
    }

    /// Builds a String from the scalar values `next` reads, each with its source width, writing
    /// UTF-8 directly instead of appending one scalar at a time.
    private static func utf8String(
        _ bytes: ArraySlice<UInt8>, maximumUTF8PerByte: Int,
        _ next: (UnsafeBufferPointer<UInt8>, Int, Int) -> (value: UInt32, width: Int)
    ) -> String {
        guard !bytes.isEmpty else { return "" }
        return bytes.withUnsafeBufferPointer { source in
            String(unsafeUninitializedCapacity: source.count * maximumUTF8PerByte + 3) { out in
                var o = 0
                var i = 0
                let end = source.count
                while i < end {
                    let (value, width) = next(source, i, end)
                    o += UTF8Output.write(value, to: out, at: o)
                    i += width
                }
                return o
            }
        }
    }
}
