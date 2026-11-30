/// Conversions between `String` and UTF-16 code units that read and write the String's UTF-8
/// storage directly. The generic standard-library paths for non-UTF-8 code units transcode one
/// scalar at a time through protocol witnesses, which dominated whole-file passes.
enum TextUnits {
    /// The same string as `String(decoding: units, as: UTF16.self)`: each unpaired surrogate
    /// becomes U+FFFD.
    static func string(_ units: ArraySlice<UInt16>) -> String {
        units.withUnsafeBufferPointer { string($0) }
    }

    static func string(_ units: [UInt16]) -> String {
        units.withUnsafeBufferPointer { string($0) }
    }

    static func string(_ units: UnsafeBufferPointer<UInt16>) -> String {
        guard !units.isEmpty else { return "" }
        let count = units.count
        return String(unsafeUninitializedCapacity: count * 3) { out in
            var o = 0
            var i = 0
            while i < count {
                let unit = units[i]
                if unit < 0x80 {
                    out[o] = UInt8(truncatingIfNeeded: unit)
                    o += 1
                } else if unit < 0x800 {
                    out[o] = UInt8(truncatingIfNeeded: 0xC0 | unit >> 6)
                    out[o + 1] = UInt8(truncatingIfNeeded: 0x80 | unit & 0x3F)
                    o += 2
                } else if unit & 0xF800 != 0xD800 {
                    o += UTF8Output.write(UInt32(unit), to: out, at: o)
                } else if unit < 0xDC00, i + 1 < count, units[i + 1] & 0xFC00 == 0xDC00 {
                    let scalar = 0x10000 + (UInt32(unit - 0xD800) << 10 | UInt32(units[i + 1] - 0xDC00))
                    o += UTF8Output.write(scalar, to: out, at: o)
                    i += 1
                } else {
                    o += UTF8Output.write(0xFFFD, to: out, at: o)
                }
                i += 1
            }
            return o
        }
    }

    /// The same units as `Array(text.utf16)`.
    static func utf16(_ text: String) -> [UInt16] {
        let fast = text.utf8.withContiguousStorageIfAvailable { bytes -> [UInt16] in
            let count = utf16Count(bytes)
            return [UInt16](unsafeUninitializedCapacity: count) { out, initialized in
                var i = 0
                var o = 0
                let n = bytes.count
                while i < n {
                    let lead = bytes[i]
                    if lead < 0x80 {
                        out[o] = UInt16(lead)
                        i += 1
                        o += 1
                    } else if lead < 0xE0 {
                        out[o] = UInt16(lead & 0x1F) << 6 | UInt16(bytes[i + 1] & 0x3F)
                        i += 2
                        o += 1
                    } else if lead < 0xF0 {
                        out[o] = UInt16(lead & 0x0F) << 12 | UInt16(bytes[i + 1] & 0x3F) << 6
                            | UInt16(bytes[i + 2] & 0x3F)
                        i += 3
                        o += 1
                    } else {
                        let scalar = UInt32(lead & 0x07) << 18 | UInt32(bytes[i + 1] & 0x3F) << 12
                            | UInt32(bytes[i + 2] & 0x3F) << 6 | UInt32(bytes[i + 3] & 0x3F)
                        let value = scalar - 0x10000
                        out[o] = UInt16(truncatingIfNeeded: 0xD800 + (value >> 10))
                        out[o + 1] = UInt16(truncatingIfNeeded: 0xDC00 + (value & 0x3FF))
                        i += 4
                        o += 2
                    }
                }
                initialized = o
            }
        }
        return fast ?? Array(text.utf16)
    }

    /// `text.utf16.count`, without the breadcrumbs the standard library builds for longer text.
    static func utf16Count(_ text: String) -> Int {
        text.utf8.withContiguousStorageIfAvailable { utf16Count($0) } ?? text.utf16.count
    }

    /// The number of Characters in `units` when that is simply their number: every unit is one
    /// that never joins a neighbor into a grapheme cluster (no marks, joiners, jamo, surrogates
    /// or line breaks). Nil when grapheme rules must decide.
    static func simpleCharacterCount(_ units: ArraySlice<UInt16>) -> Int? {
        for unit in units {
            switch unit {
            case 0x0A, 0x0D: return nil
            case 0..<0x300, 0x2010...0x2027, 0x3000...0x3029, 0x4E00...0x9FFF, 0xAC00...0xD7A3, 0xFF01...0xFF5E:
                continue
            default: return nil
            }
        }
        return units.count
    }

    /// UTF-16 length of valid UTF-8 (a String's storage).
    static func utf16Count(_ bytes: UnsafeBufferPointer<UInt8>) -> Int {
        var count = 0
        for byte in bytes {
            // Every scalar has exactly one non-continuation byte; four-byte scalars need a pair.
            if byte & 0xC0 != 0x80 { count += byte >= 0xF0 ? 2 : 1 }
        }
        return count
    }
}

enum UTF8Output {
    /// Writes the UTF-8 form of a valid scalar value and returns its length.
    @inline(__always)
    static func write(_ value: UInt32, to out: UnsafeMutableBufferPointer<UInt8>, at o: Int) -> Int {
        if value < 0x80 {
            out[o] = UInt8(truncatingIfNeeded: value)
            return 1
        }
        if value < 0x800 {
            out[o] = UInt8(truncatingIfNeeded: 0xC0 | value >> 6)
            out[o + 1] = UInt8(truncatingIfNeeded: 0x80 | value & 0x3F)
            return 2
        }
        if value < 0x10000 {
            out[o] = UInt8(truncatingIfNeeded: 0xE0 | value >> 12)
            out[o + 1] = UInt8(truncatingIfNeeded: 0x80 | value >> 6 & 0x3F)
            out[o + 2] = UInt8(truncatingIfNeeded: 0x80 | value & 0x3F)
            return 3
        }
        out[o] = UInt8(truncatingIfNeeded: 0xF0 | value >> 18)
        out[o + 1] = UInt8(truncatingIfNeeded: 0x80 | value >> 12 & 0x3F)
        out[o + 2] = UInt8(truncatingIfNeeded: 0x80 | value >> 6 & 0x3F)
        out[o + 3] = UInt8(truncatingIfNeeded: 0x80 | value & 0x3F)
        return 4
    }
}
