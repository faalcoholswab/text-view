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

    private let data: Data

    /// Only called on structurally valid units. Unassigned positions return nil.
    func scalar(in bytes: ArraySlice<UInt8>, at index: Int, width: Int, encoding: TextEncodingKind) -> Unicode.Scalar? {
        let lead = bytes[index]
        if lead < 0x80 { return Unicode.Scalar(lead) }
        if encoding == .shiftJIS && width == 1 {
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
        let value = Int(data[lookup]) | Int(data[lookup + 1]) << 8
        return value == 0 ? nil : Unicode.Scalar(value)
    }

    private func gbScalar(at pointer: Int) -> Unicode.Scalar? {
        var low = 0
        var high = (data.count - Self.gbRangeStart) / 12
        while low < high {
            let mid = low + (high - low) / 2
            let index = Self.gbRangeStart + mid * 12
            let first = readUInt32(at: index)
            if pointer < first {
                high = mid
            } else if pointer > readUInt32(at: index + 4) {
                low = mid + 1
            } else {
                return Unicode.Scalar(readUInt32(at: index + 8) + pointer - first)
            }
        }
        return nil
    }

    private func readUInt32(at index: Int) -> Int {
        Int(data[index]) | Int(data[index + 1]) << 8 | Int(data[index + 2]) << 16 | Int(data[index + 3]) << 24
    }
}
