import Foundation

// Fixed-size models need callers to pad undersized inputs and crop their outputs.
public struct SRTile: Hashable, Sendable {
    public let row: Int
    public let column: Int
    public let input: AIPixelRect

    public init(row: Int, column: Int, input: AIPixelRect) {
        self.row = row
        self.column = column
        self.input = input
    }
}

public struct SRTilePlan: Hashable, Sendable {
    public let imageWidth: Int
    public let imageHeight: Int
    public let tileWidth: Int
    public let tileHeight: Int
    public let overlap: Int
    public let columnStarts: [Int]
    public let rowStarts: [Int]

    public var columnCount: Int { columnStarts.count }
    public var rowCount: Int { rowStarts.count }

    public var tiles: [SRTile] {
        rowStarts.enumerated().flatMap { row, top in
            columnStarts.enumerated().map { column, left in
                SRTile(row: row, column: column, input: AIPixelRect(
                    x: left, y: top, width: min(tileWidth, imageWidth - left), height: min(tileHeight, imageHeight - top)
                ))
            }
        }
    }

    public func tiles(inRow row: Int) -> [SRTile] {
        tiles.filter { $0.row == row }
    }

    public func outputRect(of tile: SRTile, scale: Int) -> AIPixelRect {
        tile.input.scaled(by: scale)
    }

    public func columnWeights(scale: Int) -> [[Float]] {
        SRFeathering.axisWeights(starts: columnStarts.map { $0 * scale }, tileLength: tileWidth * scale, totalLength: imageWidth * scale)
    }

    public func rowWeights(scale: Int) -> [[Float]] {
        SRFeathering.axisWeights(starts: rowStarts.map { $0 * scale }, tileLength: tileHeight * scale, totalLength: imageHeight * scale)
    }

    public func finalOutputRows(afterTileRow row: Int, scale: Int) -> Int {
        let next = row + 1
        return next < rowStarts.count ? rowStarts[next] * scale : imageHeight * scale
    }
}

public enum SRTilePlanner {
    public static func plan(imageWidth: Int, imageHeight: Int, tileWidth: Int, tileHeight: Int, overlap: Int) -> SRTilePlan? {
        guard imageWidth > 0, imageHeight > 0, tileWidth > 1, tileHeight > 1 else { return nil }
        let shared = max(0, min(overlap, (min(tileWidth, tileHeight) - 1) / 2))
        return SRTilePlan(
            imageWidth: imageWidth, imageHeight: imageHeight, tileWidth: tileWidth, tileHeight: tileHeight,
            overlap: shared,
            columnStarts: axisStarts(length: imageWidth, tile: tileWidth, overlap: shared),
            rowStarts: axisStarts(length: imageHeight, tile: tileHeight, overlap: shared)
        )
    }

    public static func axisStarts(length: Int, tile: Int, overlap: Int) -> [Int] {
        guard length > tile else { return [0] }
        let stride = max(1, tile - overlap)
        let span = length - tile
        let gaps = (span + stride - 1) / stride
        return (0...gaps).map { index in (index * span + gaps / 2) / gaps }
    }
}

public enum SRFeathering {
    public static func axisWeights(starts: [Int], tileLength: Int, totalLength: Int) -> [[Float]] {
        guard !starts.isEmpty, tileLength > 0, totalLength > 0,
              starts.allSatisfy({ (0..<totalLength).contains($0) }) else { return [] }
        let last = starts.count - 1
        let ends = starts.map { start in start + min(tileLength, totalLength - start) }
        var raw: [[Double]] = []
        raw.reserveCapacity(starts.count)
        var sums = [Double](repeating: 0, count: totalLength)
        for (tile, start) in starts.enumerated() {
            let length = max(0, ends[tile] - start)
            let rampIn = tile > 0 ? Double(max(ends[tile - 1] - start, 1)) : 0
            let rampOut = tile < last ? Double(max(ends[tile] - starts[tile + 1], 1)) : 0
            var values = [Double](repeating: 1, count: length)
            for offset in 0..<length {
                let rising = rampIn > 0 ? min(1, (Double(offset) + 0.5) / rampIn) : 1
                let falling = rampOut > 0 ? min(1, (Double(length - offset) - 0.5) / rampOut) : 1
                values[offset] = rising * falling
                sums[start + offset] += values[offset]
            }
            raw.append(values)
        }
        return raw.enumerated().map { tile, values in
            let start = starts[tile]
            return values.enumerated().map { offset, value in
                let sum = sums[start + offset]
                return Float(sum > 0 ? value / sum : 0)
            }
        }
    }
}
