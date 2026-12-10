import Foundation

public enum SRBlendError: Error, Equatable, Sendable {
    case tileOutOfRange
    case sizeMismatch
}

// Submit RGBA8 tile rows top to bottom to avoid a full-image floating-point accumulator.
public struct SRBlendCanvas: Sendable {
    public static let channels = 4
    public let width: Int
    public let height: Int
    private var output: [UInt8]
    private var band: [Float] = []
    private var bandTop = 0
    private var bandRows = 0

    public init(width: Int, height: Int) {
        self.width = max(0, width)
        self.height = max(0, height)
        output = [UInt8](repeating: 0, count: self.width * self.height * Self.channels)
    }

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
                    guard rowWeight.isFinite, rowWeight > 0 else { continue }
                    let target = (rect.minY + y - bandTop) * rowStride + rect.minX * Self.channels
                    let origin = y * bytesPerRow
                    for x in 0..<rect.width {
                        let columnWeight = columnWeights[x]
                        guard columnWeight.isFinite, columnWeight > 0 else { continue }
                        let weight = rowWeight * columnWeight
                        guard weight.isFinite, weight > 0 else { continue }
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

    public mutating func finalizeRows(before row: Int) {
        let limit = min(max(row, bandTop), height)
        let count = min(limit - bandTop, bandRows)
        let rowStride = width * Self.channels
        if count > 0 {
            band.withUnsafeBufferPointer { accumulator in
                output.withUnsafeMutableBufferPointer { pixels in
                    let base = bandTop * rowStride
                    for index in 0..<(count * rowStride) {
                        let value = accumulator[index]
                        let clamped = value.isFinite ? min(max(value.rounded(), 0), 255) : (value > 0 ? 255 : 0)
                        pixels[base + index] = UInt8(clamped)
                    }
                }
            }
            band.removeFirst(count * rowStride)
            bandRows -= count
        }
        bandTop = limit
    }

    public mutating func finish() -> [UInt8] {
        finalizeRows(before: height)
        return output
    }
}
