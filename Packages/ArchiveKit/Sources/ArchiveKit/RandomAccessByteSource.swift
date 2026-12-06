import Foundation

public protocol RandomAccessByteSource: Sendable {
    var byteCount: UInt64 { get }

    /// Concurrent reads of stable bytes return exactly `count` bytes or throw; EOF allows count 0.
    func read(at offset: UInt64, count: Int) throws -> Data
}
