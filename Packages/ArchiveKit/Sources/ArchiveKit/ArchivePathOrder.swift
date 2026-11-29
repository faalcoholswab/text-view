import Foundation

public enum ArchivePathOrder {
    /// Orders folders before files at each level. ASCII digit runs are compared
    /// without integer conversion, then by leading zeros if the component ties.
    public static func areInIncreasingOrder(_ lhs: String, _ rhs: String) -> Bool {
        let left = lhs.utf8.split(separator: 0x2f)
        let right = rhs.utf8.split(separator: 0x2f)
        for index in 0..<min(left.count, right.count) {
            let leftFolder = index + 1 < left.count || lhs.utf8.last == 0x2f
            let rightFolder = index + 1 < right.count || rhs.utf8.last == 0x2f
            if leftFolder != rightFolder { return leftFolder }
            let order = compareComponent(String(decoding: left[index], as: UTF8.self),
                                         String(decoding: right[index], as: UTF8.self))
            if order != 0 { return order < 0 }
        }
        if left.count != right.count { return left.count < right.count }
        return lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
    }

    private static func compareComponent(_ lhs: String, _ rhs: String) -> Int {
        let left = Array(archiveCaseKey(lhs).utf8)
        let right = Array(archiveCaseKey(rhs).utf8)
        var i = 0
        var j = 0
        var zerosOrder = 0
        while i < left.count, j < right.count {
            let leftDigit = isDigit(left[i])
            let rightDigit = isDigit(right[j])
            if leftDigit != rightDigit { return leftDigit ? -1 : 1 }
            let iEnd = endOfRun(left, startingAt: i, digits: leftDigit)
            let jEnd = endOfRun(right, startingAt: j, digits: rightDigit)
            if leftDigit {
                let a = left[i..<iEnd].drop(while: { $0 == 0x30 })
                let b = right[j..<jEnd].drop(while: { $0 == 0x30 })
                if a.count != b.count { return a.count < b.count ? -1 : 1 }
                if a.lexicographicallyPrecedes(b) { return -1 }
                if b.lexicographicallyPrecedes(a) { return 1 }
                if zerosOrder == 0, iEnd - i != jEnd - j {
                    zerosOrder = iEnd - i < jEnd - j ? -1 : 1
                }
            } else {
                // Swift String ordering treats canonically equivalent spellings as equal.
                let a = String(decoding: left[i..<iEnd], as: UTF8.self)
                let b = String(decoding: right[j..<jEnd], as: UTF8.self)
                if a != b { return a < b ? -1 : 1 }
            }
            i = iEnd
            j = jEnd
        }
        if i < left.count { return 1 }
        if j < right.count { return -1 }
        return zerosOrder
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        byte >= 0x30 && byte <= 0x39
    }

    private static func endOfRun(_ bytes: [UInt8], startingAt start: Int, digits: Bool) -> Int {
        var end = start + 1
        while end < bytes.count, isDigit(bytes[end]) == digits { end += 1 }
        return end
    }
}

/// Use Swift's locale-independent mappings, per scalar so context does not
/// affect collisions. The uppercase round trip catches expansions (ß/SS)
/// and alternate lowercase forms (ς/σ); dotless i stays distinct.
func archiveCaseKey(_ value: String) -> String {
    if value.utf8.allSatisfy({ $0 < 0x80 }) { return value.lowercased() }
    var key = ""
    // Order combining marks before folding can turn one into a base letter.
    for scalar in value.decomposedStringWithCanonicalMapping.unicodeScalars {
        if scalar.value == 0x0131 {
            key.unicodeScalars.append(scalar)
        } else {
            key += String(scalar).lowercased().uppercased().lowercased()
        }
    }
    return key.precomposedStringWithCanonicalMapping
}
