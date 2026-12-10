import Foundation

public enum ArchivePathOrder {
    public static func areInIncreasingOrder(_ lhs: String, _ rhs: String) -> Bool {
        let leftParts = lhs.utf8.split(separator: 0x2f)
        let rightParts = rhs.utf8.split(separator: 0x2f)
        let leftTrailing = lhs.utf8.last == 0x2f
        let rightTrailing = rhs.utf8.last == 0x2f
        for index in 0..<min(leftParts.count, rightParts.count) {
            let leftIsFolder = index + 1 < leftParts.count || leftTrailing
            let rightIsFolder = index + 1 < rightParts.count || rightTrailing
            if leftIsFolder != rightIsFolder { return leftIsFolder }
            if leftParts[index].elementsEqual(rightParts[index]) { continue }
            let left = Component(String(decoding: leftParts[index], as: UTF8.self), isFolder: leftIsFolder)
            let right = Component(String(decoding: rightParts[index], as: UTF8.self), isFolder: rightIsFolder)
            let order = left.compare(to: right)
            if order != 0 { return order < 0 }
        }
        if leftParts.count != rightParts.count { return leftParts.count < rightParts.count }
        return lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
    }

    public static func sorted(_ paths: [String]) -> [String] {
        sorted(paths, by: { $0 })
    }

    public static func sorted<T>(_ items: [T], by path: (T) -> String) -> [T] {
        var keyed = items.map { (item: $0, key: SortKey(path($0))) }
        keyed.sort { $0.key < $1.key }
        return keyed.map { $0.item }
    }

    struct SortKey: Comparable, Sendable {
        private let path: String
        private let components: [Component]

        init(_ path: String) {
            self.path = path
            let parts = path.utf8.split(separator: 0x2f)
            let trailingSlash = path.utf8.last == 0x2f
            components = parts.enumerated().map { index, part in
                Component(String(decoding: part, as: UTF8.self), isFolder: index + 1 < parts.count || trailingSlash)
            }
        }

        static func == (lhs: SortKey, rhs: SortKey) -> Bool {
            lhs.path.utf8.elementsEqual(rhs.path.utf8)
        }

        static func < (lhs: SortKey, rhs: SortKey) -> Bool {
            for (left, right) in zip(lhs.components, rhs.components) {
                if left.isFolder != right.isFolder { return left.isFolder }
                let order = left.compare(to: right)
                if order != 0 { return order < 0 }
            }
            if lhs.components.count != rhs.components.count { return lhs.components.count < rhs.components.count }
            return lhs.path.utf8.lexicographicallyPrecedes(rhs.path.utf8)
        }
    }

    private struct Component: Sendable {
        private enum Chunk: Sendable {
            case digits(significant: ArraySlice<UInt8>, width: Int)
            case text(String)
        }

        let isFolder: Bool
        private let chunks: [Chunk]

        init(_ value: String, isFolder: Bool) {
            self.isFolder = isFolder
            let bytes = Array(archiveCaseKey(value).utf8)
            var chunks: [Chunk] = []
            var start = 0
            while start < bytes.count {
                let digits = Self.isDigit(bytes[start])
                var end = start + 1
                while end < bytes.count, Self.isDigit(bytes[end]) == digits { end += 1 }
                let run = bytes[start..<end]
                if digits {
                    chunks.append(.digits(significant: run.drop(while: { $0 == 0x30 }), width: run.count))
                } else {
                    chunks.append(.text(String(decoding: run, as: UTF8.self)))
                }
                start = end
            }
            self.chunks = chunks
        }

        func compare(to other: Component) -> Int {
            var zerosOrder = 0
            for (left, right) in zip(chunks, other.chunks) {
                switch (left, right) {
                case let (.digits(a, aWidth), .digits(b, bWidth)):
                    if a.count != b.count { return a.count < b.count ? -1 : 1 }
                    if a.lexicographicallyPrecedes(b) { return -1 }
                    if b.lexicographicallyPrecedes(a) { return 1 }
                    if zerosOrder == 0, aWidth != bWidth { zerosOrder = aWidth < bWidth ? -1 : 1 }
                case let (.text(a), .text(b)):
                    if a != b { return a < b ? -1 : 1 }
                case (.digits, .text): return -1
                case (.text, .digits): return 1
                }
            }
            if chunks.count != other.chunks.count { return chunks.count < other.chunks.count ? -1 : 1 }
            return zerosOrder
        }

        private static func isDigit(_ byte: UInt8) -> Bool {
            byte >= 0x30 && byte <= 0x39
        }
    }
}

// The uppercase round trip catches ß/SS and ς/σ without locale or context.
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
