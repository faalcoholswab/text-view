import Foundation

/// Positional access to a stable byte sequence. Reads may be made concurrently.
public protocol RandomAccessByteSource: Sendable {
    var byteCount: UInt64 { get }

    /// Returns exactly `count` bytes or throws. An offset at EOF is valid for a zero-length read.
    func read(at offset: UInt64, count: Int) throws -> Data
}
