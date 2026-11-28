import Foundation

public enum SRBlendError: Error, Equatable, Sendable {
    /// The tile lies outside the canvas, or reaches rows already finalized.
    case tileOutOfRange
    /// The pixel buffer or weights do not match the tile's size.
    case sizeMismatch
}

/// Blends model output tiles (RGBA8) into one image with separable overlap weights. Tile rows are
/// added top to bottom; only the rows still being blended are accumulated in floating point, so
/// a large page needs its 8-bit output plus about two tile rows of accumulator, not a full float copy.
public struct SRBlendCanvas: Sendable {
    public static let channels = 4
    public let width: Int
    public let height: Int
    private var output: [UInt8]
    /// Rows `bandTop ..< bandTop + bandRows` in progress, `width × channels` floats each.
    private var band: [Float] = []
    private var bandTop = 0
    private var bandRows = 0

    public init(width: Int, height: Int) {
        self.width = max(0, width)
        self.height = max(0, height)
        output = [UInt8](repeating: 0, count: self.width * self.height * Self.channels)
    }

    /// Adds `pixels` (RGBA8 rows of `bytesPerRow`, at least `rect.width × 4` wide) covering
    /// `rect`, each pixel weighted by `columnWeights[x] × rowWeights[y]`.
    public mutating func add(
        _ pixels: [UInt8], bytesPerRow: Int, at rect: AIPixelRect, columnWeights: [Float], rowWeights: [Float]
    ) throws {
        guard rect.minX >= 0, rect.minY >= bandTop, rect.maxX <= width, rect.maxY <= height,
              rect.width > 0, rect.height > 0 else { throw SRBlendError.tileOutOfRange }
        guard columnWeights.count >= rect.width, rowWeights.count >= rect.height,
              bytesPerRow >= rect.width * Self.channels,
              pixels.count >= bytesPerRow * (rect.height - 1) + rect.width * Self.channels else {
            throw SRBlendError.sizeMismatch
        }
        let needed = rect.maxY - bandTop
        if needed > bandRows {
            band.append(contentsOf: [Float](repeating: 0, count: (needed - bandRows) * width * Self.channels))
            bandRows = needed
        }
        let rowStride = width * Self.channels
        band.withUnsafeMutableBufferPointer { accumulator in
            pixels.withUnsafeBufferPointer { source in
                for y in 0..<rect.height {
                    let rowWeight = rowWeights[y]
                    guard rowWeight > 0 else { continue }
                    let target = (rect.minY + y - bandTop) * rowStride + rect.minX * Self.channels
                    let origin = y * bytesPerRow
                    for x in 0..<rect.width {
                        let weight = rowWeight * columnWeights[x]
                        guard weight > 0 else { continue }
                        let to = target + x * Self.channels
                        let from = origin + x * Self.channels
                        for channel in 0..<Self.channels {
                            accumulator[to + channel] += Float(source[from + channel]) * weight
                        }
                    }
                }
            }
        }
    }

    /// Writes every accumulated row above `row` to the output; later tiles may not reach them.
    public mutating func finalizeRows(before row: Int) {
        let limit = min(max(row, bandTop), height)
        let count = min(limit - bandTop, bandRows)
        let rowStride = width * Self.channels
        if count > 0 {
            band.withUnsafeBufferPointer { accumulator in
                output.withUnsafeMutableBufferPointer { pixels in
                    let base = bandTop * rowStride
                    for index in 0..<(count * rowStride) {
                        pixels[base + index] = UInt8(clamping: Int(accumulator[index].rounded()))
                    }
                }
            }
            band.removeFirst(count * rowStride)
            bandRows -= count
        }
        bandTop = limit
    }

    /// The blended RGBA8 image, `width × 4` bytes per row; finalizes all remaining rows.
    public mutating func finish() -> [UInt8] {
        finalizeRows(before: height)
        return output
    }
}
