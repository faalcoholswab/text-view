enum TextBoundaries {
    // Invalid widths group exactly the valid prefix of a broken UTF-8 scalar,
    // matching Swift's replacement semantics. A sample may end on that prefix.
    @inline(__always)
    static func utf8<Bytes: RandomAccessCollection>(_ bytes: Bytes, at i: Int) -> (width: Int, invalid: Bool)
    where Bytes.Index == Int, Bytes.Element == UInt8 {
        let width: Int
        let firstTrail: ClosedRange<UInt8>
        switch bytes[i] {
        case 0x00...0x7F: return (1, false)
        case 0xC2...0xDF: width = 2; firstTrail = 0x80...0xBF
        case 0xE0: width = 3; firstTrail = 0xA0...0xBF
        case 0xE1...0xEC, 0xEE...0xEF: width = 3; firstTrail = 0x80...0xBF
        case 0xED: width = 3; firstTrail = 0x80...0x9F
        case 0xF0: width = 4; firstTrail = 0x90...0xBF
        case 0xF1...0xF3: width = 4; firstTrail = 0x80...0xBF
        case 0xF4: width = 4; firstTrail = 0x80...0x8F
        default: return (1, true)
        }
        for j in 1..<width {
            guard j < bytes.endIndex - i else { return (j, false) }
            let range = j == 1 ? firstTrail : 0x80...0xBF
            guard range.contains(bytes[i + j]) else { return (j, true) }
        }
        return (width, false)
    }

    static func isCP949Lead(_ byte: UInt8) -> Bool { (0x81...0xFE).contains(byte) }

    static func cp949Width<Bytes: RandomAccessCollection>(_ bytes: Bytes, at i: Int) -> Int
    where Bytes.Index == Int, Bytes.Element == UInt8 {
        guard bytes.endIndex - i >= 2 else { return 1 }
        return isCP949Pair(bytes[i], bytes[i + 1]) ? 2 : 1
    }

    static func isCP949Pair(_ lead: UInt8, _ trail: UInt8) -> Bool {
        guard isCP949Lead(lead) else { return false }
        if lead <= 0xC5 {
            return (0x41...0x5A).contains(trail) || (0x61...0x7A).contains(trail)
                || (0x81...0xFE).contains(trail)
        }
        if lead == 0xC6 && (0x41...0x52).contains(trail) { return true }
        return (0xA1...0xFE).contains(trail)
    }

    static func isBig5Pair(_ lead: UInt8, _ trail: UInt8) -> Bool {
        (0x81...0xFE).contains(lead) && ((0x40...0x7E).contains(trail) || (0xA1...0xFE).contains(trail))
    }

    /// `legacy(.big5, ...).width`.
    static func big5Width<Bytes: RandomAccessCollection>(_ bytes: Bytes, at i: Int) -> Int
    where Bytes.Index == Int, Bytes.Element == UInt8 {
        guard bytes.endIndex - i >= 2 else { return 1 }
        return isBig5Pair(bytes[i], bytes[i + 1]) ? 2 : 1
    }

    /// The same structural units drive decoding, seeking and source-offset mapping.
    /// An unmapped but well-formed unit consumes its full width; an invalid lead
    /// consumes one byte, so it cannot swallow the following ASCII.
    @inline(__always)
    static func legacy<Bytes: RandomAccessCollection>(
        _ encoding: TextEncodingKind, in bytes: Bytes, at index: Int
    ) -> (width: Int, invalid: Bool, incomplete: Bool)
    where Bytes.Index == Int, Bytes.Element == UInt8 {
        let lead = bytes[index]
        if lead < 0x80 { return (1, false, false) }
        let remaining = bytes.endIndex - index
        let trail: UInt8? = remaining > 1 ? bytes[index + 1] : nil
        switch encoding {
        case .cp949:
            guard isCP949Lead(lead) else { break }
            guard let trail else { return (1, true, true) }
            if isCP949Pair(lead, trail) { return (2, false, false) }
        case .shiftJIS:
            if (0xA1...0xDF).contains(lead) || lead == 0x80 || lead == 0xA0 || lead >= 0xFD {
                return (1, false, false)
            }
            guard (0x81...0x9F).contains(lead) || (0xE0...0xFC).contains(lead) else { break }
            guard let trail else { return (1, true, true) }
            if (0x40...0xFC).contains(trail) && trail != 0x7F { return (2, false, false) }
        case .eucJP:
            guard lead == 0x8E || lead == 0x8F || (0xA1...0xFE).contains(lead) else { break }
            guard let trail else { return (1, true, true) }
            if lead == 0x8E {
                if (0xA1...0xDF).contains(trail) { return (2, false, false) }
            } else if (0xA1...0xFE).contains(trail) {
                if lead != 0x8F { return (2, false, false) }
                guard remaining > 2 else { return (1, true, true) }
                if (0xA1...0xFE).contains(bytes[index + 2]) { return (3, false, false) }
            }
        case .gb18030:
            guard (0x81...0xFE).contains(lead) else { break }
            guard let trail else { return (1, true, true) }
            if (0x40...0xFE).contains(trail) && trail != 0x7F { return (2, false, false) }
            if (0x30...0x39).contains(trail) {
                guard remaining > 2 else { return (1, true, true) }
                guard (0x81...0xFE).contains(bytes[index + 2]) else { break }
                guard remaining > 3 else { return (1, true, true) }
                if (0x30...0x39).contains(bytes[index + 3]) { return (4, false, false) }
            }
        case .big5:
            guard (0x81...0xFE).contains(lead) else { break }
            guard let trail else { return (1, true, true) }
            if (0x40...0x7E).contains(trail) || (0xA1...0xFE).contains(trail) {
                return (2, false, false)
            }
        default:
            preconditionFailure("Expected a legacy multibyte encoding")
        }
        return (1, true, false)
    }

    /// These ASCII bytes cannot occur anywhere inside a multibyte unit.
    static func isLegacySeekAnchor(_ byte: UInt8, encoding: TextEncodingKind) -> Bool {
        switch encoding {
        case .cp949: return byte < 0x41
        case .shiftJIS, .big5: return byte < 0x40
        case .eucJP: return byte < 0x80
        case .gb18030: return byte < 0x30
        default: return false
        }
    }

    static func utf16Unit<Bytes: RandomAccessCollection>(_ bytes: Bytes, at i: Int, littleEndian: Bool) -> UInt16
    where Bytes.Index == Int, Bytes.Element == UInt8 {
        let first = UInt16(bytes[i])
        let second = UInt16(bytes[i + 1])
        return littleEndian ? first | (second << 8) : (first << 8) | second
    }

    static func isHighSurrogate(_ unit: UInt16) -> Bool { (0xD800...0xDBFF).contains(unit) }
    static func isLowSurrogate(_ unit: UInt16) -> Bool { (0xDC00...0xDFFF).contains(unit) }

    @inline(__always)
    static func width<Bytes: RandomAccessCollection>(_ encoding: TextEncodingKind, in bytes: Bytes, at index: Int) -> Int
    where Bytes.Index == Int, Bytes.Element == UInt8 {
        let remaining = bytes.endIndex - index
        switch encoding {
        case .utf8: return utf8(bytes, at: index).width
        // The same widths as `legacy`, for the two-byte schemes most files use.
        case .cp949: return cp949Width(bytes, at: index)
        case .big5: return big5Width(bytes, at: index)
        case .shiftJIS, .eucJP, .gb18030:
            return legacy(encoding, in: bytes, at: index).width
        case .windows1252: return 1
        case .utf32LE, .utf32BE: return min(4, remaining)
        case .utf16LE, .utf16BE:
            let littleEndian = encoding == .utf16LE
            if remaining >= 4,
               isHighSurrogate(utf16Unit(bytes, at: index, littleEndian: littleEndian)),
               isLowSurrogate(utf16Unit(bytes, at: index + 2, littleEndian: littleEndian)) {
                return 4
            }
            return min(2, remaining)
        }
    }
}
