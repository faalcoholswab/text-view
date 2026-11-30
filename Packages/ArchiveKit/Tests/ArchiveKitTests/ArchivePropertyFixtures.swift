import ArchiveKit
import CZlib
import Foundation

struct ArchivePropertyRandom {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58476D1CE4E5B9
        value = (value ^ (value >> 27)) &* 0x94D049BB133111EB
        return value ^ (value >> 31)
    }

    mutating func bytes(_ count: Int) -> Data {
        Data((0..<count).map { _ in UInt8(truncatingIfNeeded: next()) })
    }
}

final class ArchivePropertySource: RandomAccessByteSource, @unchecked Sendable {
    let data: Data
    let watched: Range<Int>
    let refuseWatched: Bool
    private let lock = NSLock()
    private var matchedBytes = 0

    init(_ data: Data, watching: Range<Int> = 0..<0, refuseWatched: Bool = false) {
        self.data = data
        watched = watching
        self.refuseWatched = refuseWatched
    }

    var byteCount: UInt64 { UInt64(data.count) }
    var watchedBytes: Int { lock.withLock { matchedBytes } }

    func read(at offset: UInt64, count: Int) throws -> Data {
        guard let start = Int(exactly: offset), start <= data.count, count <= data.count - start else {
            throw ArchiveOpenError.unreadableFile
        }
        let range = start..<(start + count)
        let overlap = range.clamped(to: watched).count
        lock.withLock { matchedBytes += overlap }
        if refuseWatched && overlap > 0 { throw ArchiveOpenError.unreadableFile }
        return data.subdata(in: range)
    }
}

func propertyLE<T: FixedWidthInteger>(_ value: T) -> Data {
    withUnsafeBytes(of: value.littleEndian) { Data($0) }
}

extension Data {
    mutating func setPropertyLE<T: FixedWidthInteger>(_ value: T, at offset: Int) {
        let bytes = propertyLE(value)
        replaceSubrange(offset..<(offset + bytes.count), with: bytes)
    }
}

func propertyCRC(_ data: Data) -> UInt32 {
    data.withUnsafeBytes { raw in
        UInt32(crc32(0, raw.bindMemory(to: UInt8.self).baseAddress, uInt(raw.count)))
    }
}
