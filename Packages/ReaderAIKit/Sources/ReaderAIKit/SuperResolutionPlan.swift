import Foundation

/// One model input: a tile of the source image. Tiles are full model-input size except on an axis
/// where the whole image is smaller, where the caller pads the input and crops the output.
public struct SRTile: Hashable, Sendable {
    public let row: Int
    public let column: Int
    /// Source pixels fed to the model, inside the image.
    public let input: AIPixelRect

    public init(row: Int, column: Int, input: AIPixelRect) {
        self.row = row
        self.column = column
        self.input = input
    }
}

/// How an image is cut into overlapping model tiles and blended back together.
public struct SRTilePlan: Hashable, Sendable {
    public let imageWidth: Int
    public let imageHeight: Int
    public let tileWidth: Int
    public let tileHeight: Int
    /// The minimum overlap between neighbouring tiles; blending fades across the actual overlap.
    public let overlap: Int
    public let columnStarts: [Int]
    public let rowStarts: [Int]

    public var columnCount: Int { columnStarts.count }
    public var rowCount: Int { rowStarts.count }
    public var tileCount: Int { columnCount * rowCount }

    /// Tiles in row-major order, the order `SRBlendCanvas` needs them in.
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

    /// The output pixels a tile's model result covers.
    public func outputRect(of tile: SRTile, scale: Int) -> AIPixelRect {
        tile.input.scaled(by: scale)
    }

    /// Per-column horizontal blend weights at output resolution: `[column][x within the tile]`.
    public func columnWeights(scale: Int) -> [[Float]] {
        SRFeathering.axisWeights(starts: columnStarts.map { $0 * scale }, tileLength: tileWidth * scale, totalLength: imageWidth * scale)
    }

    /// Per-row vertical blend weights at output resolution: `[row][y within the tile]`.
    public func rowWeights(scale: Int) -> [[Float]] {
        SRFeathering.axisWeights(starts: rowStarts.map { $0 * scale }, tileLength: tileHeight * scale, totalLength: imageHeight * scale)
    }

    /// Output rows above this are final once tile row `row` is blended: no later tile row reaches them.
    public func finalOutputRows(afterTileRow row: Int, scale: Int) -> Int {
        let next = row + 1
        return next < rowStarts.count ? rowStarts[next] * scale : imageHeight * scale
    }
}

public enum SRTilePlanner {
    /// Plans tiles of the model's fixed input size with at least `overlap` pixels shared by
    /// neighbours, spread evenly so the last tile ends exactly at the image edge. Nil for an
    /// empty image or tile. The overlap is capped below half a tile.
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

    /// Tile starts along one axis: `[0]` when one tile covers it, otherwise the fewest evenly
    /// spaced starts whose neighbours share at least `overlap` pixels, the last at `length - tile`.
    public static func axisStarts(length: Int, tile: Int, overlap: Int) -> [Int] {
        guard length > tile else { return [0] }
        let stride = max(1, tile - overlap)
        let span = length - tile
        let gaps = (span + stride - 1) / stride
        return (0...gaps).map { index in (index * span + gaps / 2) / gaps }
    }
}

/// Overlap blending weights. Each tile ramps in linearly across the whole overlap it shares with
/// the previous tile and out across the overlap with the next one; the ramps are normalized pixel
/// by pixel, so the weights of every tile covering a pixel sum to 1 (also where three tiles
/// meet) and a seam fades across the overlap instead of showing as an edge. Image borders keep
/// full weight.
public enum SRFeathering {
    /// Weights along one axis: `[tile][offset within the tile]`. Tile `i` covers
    /// `starts[i] ..< min(starts[i] + tileLength, totalLength)`; starts are ascending.
    public static func axisWeights(starts: [Int], tileLength: Int, totalLength: Int) -> [[Float]] {
        guard !starts.isEmpty, tileLength > 0, totalLength > 0 else { return [] }
        let last = starts.count - 1
        let ends = starts.map { min($0 + tileLength, totalLength) }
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
