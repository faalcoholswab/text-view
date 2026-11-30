import Foundation

/// Bundled mappings keep structural and unassigned-byte behavior independent
/// of the OS's iconv implementation and its GB18030 standard revision.
struct LegacyTextMappings {
    struct Grid {
        let leads: ClosedRange<Int>
        let trails: ClosedRange<Int>
        let offset: Int

        var end: Int { offset + 2 * leads.count * trails.count }

        func index(lead: UInt8, trail: UInt8) -> Int {
            offset + 2 * ((Int(lead) - leads.lowerBound) * trails.count + Int(trail) - trails.lowerBound)
        }
    }

    private static let korean = Grid(leads: 0x81...0xFE, trails: 0x41...0xFE, offset: 0)
    private static let shiftJIS = Grid(leads: 0x81...0xFC, trails: 0x40...0xFC, offset: korean.end)
    private static let eucJP = Grid(leads: 0xA1...0xFE, trails: 0xA1...0xFE, offset: shiftJIS.end)
    private static let jis0212 = Grid(leads: 0xA1...0xFE, trails: 0xA1...0xFE, offset: eucJP.end)
    private static let gb18030 = Grid(leads: 0x81...0xFE, trails: 0x40...0xFE, offset: jis0212.end)
    private static let big5 = Grid(leads: 0x81...0xFE, trails: 0x40...0xFE, offset: gb18030.end)
    private static let gbRangeStart = big5.end

    static let bundled: LegacyTextMappings? = {
        guard let url = Bundle.module.url(forResource: "LegacyMappings", withExtension: "bin"),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              data.count > gbRangeStart, (data.count - gbRangeStart).isMultiple(of: 12) else { return nil }
        return LegacyTextMappings(data: data)
    }()

    /// The little-endian grid values and GB18030 range records, unpacked once: reading `Data`
    /// byte by byte dominated decoding.
    private let grid: [UInt16]
    private let ranges: [UInt32]

    private init(data: Data) {
        let bytes = [UInt8](data)
        grid = stride(from: 0, to: Self.gbRangeStart, by: 2).map { UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8 }
        ranges = stride(from: Self.gbRangeStart, to: bytes.count, by: 4).map {
            UInt32(bytes[$0]) | UInt32(bytes[$0 + 1]) << 8 | UInt32(bytes[$0 + 2]) << 16 | UInt32(bytes[$0 + 3]) << 24
        }
    }

    /// Only called on structurally valid units. Unassigned positions return nil.
    @inline(__always)
    func scalar<Bytes: RandomAccessCollection>(
        in bytes: Bytes, at index: Int, width: Int, encoding: TextEncodingKind
    ) -> Unicode.Scalar? where Bytes.Index == Int, Bytes.Element == UInt8 {
        let lead = bytes[index]
        if lead < 0x80 { return Unicode.Scalar(lead) }
        if case .shiftJIS = encoding, width == 1 {
            switch lead {
            case 0x80: return "\u{0080}"
            case 0xA0: return "\u{F8F0}"
            case 0xFD...0xFF: return Unicode.Scalar(0xF8F1 + Int(lead - 0xFD))
            default: return Unicode.Scalar(0xFF61 + Int(lead - 0xA1))
            }
        }
        let trail = bytes[index + 1]
        let lookup: Int
        switch encoding {
        case .cp949: lookup = Self.korean.index(lead: lead, trail: trail)
        case .shiftJIS: lookup = Self.shiftJIS.index(lead: lead, trail: trail)
        case .eucJP:
            switch lead {
            case 0x8E: return Unicode.Scalar(0xFF61 + Int(trail - 0xA1))
            case 0x8F: lookup = Self.jis0212.index(lead: trail, trail: bytes[index + 2])
            default: lookup = Self.eucJP.index(lead: lead, trail: trail)
            }
        case .gb18030:
            if width == 4 {
                let pair = Int(lead - 0x81) * 10 + Int(trail - 0x30)
                let third = Int(bytes[index + 2] - 0x81)
                let fourth = Int(bytes[index + 3] - 0x30)
                return gbScalar(at: (pair * 126 + third) * 10 + fourth)
            }
            lookup = Self.gb18030.index(lead: lead, trail: trail)
        case .big5: lookup = Self.big5.index(lead: lead, trail: trail)
        default: preconditionFailure("Expected a legacy multibyte encoding")
        }
        let value = Int(grid[lookup / 2])
        return value == 0 ? nil : Unicode.Scalar(value)
    }

    /// Decodes CP949 or Big5, whose units are a byte below 0x80 or a lead and trail pair, to the
    /// same text as `TextBoundaries.legacy` units looked up through `scalar(in:)`.
    func decodePairs(_ source: UnsafeBufferPointer<UInt8>, big5: Bool) -> String {
        let table = big5 ? Self.big5 : Self.korean
        let base = table.offset / 2 - table.leads.lowerBound * table.trails.count - table.trails.lowerBound
        let trailCount = table.trails.count
        return grid.withUnsafeBufferPointer { grid in
            // A unit decodes to at most three UTF-8 bytes per source byte.
            String(unsafeUninitializedCapacity: source.count * 3) { out in
                var o = 0
                var index = 0
                let count = source.count
                while index < count {
                    let lead = source[index]
                    if lead < 0x80 {
                        out[o] = lead
                        o += 1
                        index += 1
                        continue
                    }
                    var value: UInt32 = 0
                    if index + 1 < count {
                        let trail = source[index + 1]
                        if big5 ? TextBoundaries.isBig5Pair(lead, trail) : TextBoundaries.isCP949Pair(lead, trail) {
                            value = UInt32(grid[base + Int(lead) * trailCount + Int(trail)])
                            index += 1
                        }
                    }
                    // Like `Unicode.Scalar(_:)`, a surrogate value is not a scalar.
                    let valid = value != 0 && !(0xD800...0xDFFF).contains(value)
                    o += UTF8Output.write(valid ? value : 0xFFFD, to: out, at: o)
                    index += 1
                }
                return o
            }
        }
    }

    private func gbScalar(at pointer: Int) -> Unicode.Scalar? {
        var low = 0
        var high = ranges.count / 3
        while low < high {
            let mid = low + (high - low) / 2
            let index = mid * 3
            let first = Int(ranges[index])
            if pointer < first {
                high = mid
            } else if pointer > Int(ranges[index + 1]) {
                low = mid + 1
            } else {
                return Unicode.Scalar(Int(ranges[index + 2]) + pointer - first)
            }
        }
        return nil
    }
}
