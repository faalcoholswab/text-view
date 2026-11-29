import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

enum ZipFileError: Error {
    case unreadable
    case shortRead
    case unsupportedExtraField(UInt16)
}

/// Keeps the original file open, without a shared seek position.
final class ZipFile: RandomAccessByteSource {
    let byteCount: UInt64
    private let descriptor: CInt

    init(url: URL) throws {
        guard url.isFileURL else { throw ZipFileError.unreadable }
        let fd = url.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW) } ?? -1
        }
        guard fd >= 0 else { throw ZipFileError.unreadable }
        var info = stat()
        guard fstat(fd, &info) == 0, (UInt32(info.st_mode) & UInt32(S_IFMT)) == UInt32(S_IFREG),
              info.st_size >= 0 else {
            _ = close(fd)
            throw ZipFileError.unreadable
        }
        descriptor = fd
        byteCount = UInt64(info.st_size)
    }

    deinit {
        _ = close(descriptor)
    }

    func read(at offset: UInt64, count: Int) throws -> Data {
        guard count >= 0, offset <= byteCount, UInt64(count) <= byteCount - offset else {
            throw ZipFileError.shortRead
        }
        var bytes = Data(count: count)
        if count == 0 { return bytes }
        try bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            var done = 0
            while done < count {
                let n = pread(descriptor, buffer.baseAddress!.advanced(by: done),
                              count - done, off_t(offset + UInt64(done)))
                if n > 0 {
                    done += n
                } else if n == 0 {
                    throw ZipFileError.shortRead
                } else if errno != EINTR {
                    throw ZipFileError.unreadable
                }
            }
        }
        return bytes
    }
}

struct ZipInput: Sendable {
    private let source: any RandomAccessByteSource
    let byteCount: UInt64

    init(_ source: any RandomAccessByteSource) {
        self.source = source
        byteCount = source.byteCount
    }

    func read(at offset: UInt64, count: Int, before end: UInt64) throws -> Data {
        guard count >= 0, end <= byteCount, offset <= end, UInt64(count) <= end - offset else {
            throw ZipFileError.shortRead
        }
        guard count > 0 else { return Data() }
        let bytes: Data
        do {
            bytes = try source.read(at: offset, count: count)
        } catch ZipFileError.shortRead {
            throw ZipFileError.shortRead
        } catch let error as CancellationError {
            throw error
        } catch let failure as RemoteByteSourceFailure {
            throw failure.underlying
        } catch {
            throw ZipFileError.unreadable
        }
        guard bytes.count == count else { throw ZipFileError.shortRead }
        return bytes
    }

    func readBytes(at offset: UInt64, count: Int, before end: UInt64) throws -> [UInt8] {
        try Array(read(at: offset, count: count, before: end))
    }
}

extension RandomAccessCollection where Element == UInt8, Index == Int {
    func zipUInt16(at offset: Int) -> UInt16 {
        let index = startIndex + offset
        return UInt16(self[index]) | (UInt16(self[index + 1]) << 8)
    }

    func zipUInt32(at offset: Int) -> UInt32 {
        UInt32(zipUInt16(at: offset)) | (UInt32(zipUInt16(at: offset + 2)) << 16)
    }

    func zipUInt64(at offset: Int) -> UInt64 {
        UInt64(zipUInt32(at: offset)) | (UInt64(zipUInt32(at: offset + 4)) << 32)
    }
}

struct ZipExtraFields {
    let zip64: ArraySlice<UInt8>?
    let unicodePath: ArraySlice<UInt8>?
    let unsupportedTag: UInt16?

    init(_ extra: ArraySlice<UInt8>, rejectUnsupported: Bool = true) throws {
        var zip64: ArraySlice<UInt8>?
        var unicodePath: ArraySlice<UInt8>?
        var unsupportedTag: UInt16?
        var index = extra.startIndex
        while index < extra.endIndex {
            guard extra.endIndex - index >= 4 else { throw ZipFileError.shortRead }
            let tag = extra.zipUInt16(at: index - extra.startIndex)
            let length = Int(extra.zipUInt16(at: index - extra.startIndex + 2))
            index += 4
            guard length <= extra.endIndex - index else { throw ZipFileError.shortRead }
            switch tag {
            case 0x0001:
                guard zip64 == nil else { throw ZipFileError.shortRead }
                zip64 = extra[index..<(index + length)]
            case 0x7075:
                guard unicodePath == nil else { throw ZipFileError.shortRead }
                unicodePath = extra[index..<(index + length)]
            case 0x756e:
                // ASi Unix supplies a second file type and can declare a symlink
                // or special file that contradicts the central attributes.
                if rejectUnsupported { throw ZipFileError.unsupportedExtraField(tag) }
                unsupportedTag = tag
            default: break
            }
            index += length
        }
        self.zip64 = zip64
        self.unicodePath = unicodePath
        self.unsupportedTag = unsupportedTag
    }
}

/// Central ZIP64 extra data contains only the values whose fixed fields are saturated, in field order.
struct Zip64Values {
    var extra: ArraySlice<UInt8>

    init(_ extra: ArraySlice<UInt8>?) {
        self.extra = extra ?? []
    }

    static func localSizes(
        uncompressed: UInt32, compressed: UInt32, extra: ArraySlice<UInt8>?
    ) throws -> (uncompressed: UInt64, compressed: UInt64) {
        guard uncompressed == .max || compressed == .max else {
            return (UInt64(uncompressed), UInt64(compressed))
        }
        // The local layout reserves both size slots, even if only one fixed field is saturated.
        guard let extra, extra.count >= 16 else { throw ZipFileError.shortRead }
        return (
            uncompressed == .max ? extra.zipUInt64(at: 0) : UInt64(uncompressed),
            compressed == .max ? extra.zipUInt64(at: 8) : UInt64(compressed)
        )
    }

    mutating func sizeOrOffset(_ value: UInt32) throws -> UInt64 {
        guard value == .max else { return UInt64(value) }
        guard extra.count >= 8 else { throw ZipFileError.shortRead }
        let number = extra.zipUInt64(at: 0)
        extra = extra.dropFirst(8)
        return number
    }

    func disk(_ value: UInt16) throws -> UInt32 {
        guard value == .max else { return UInt32(value) }
        guard extra.count >= 4 else { throw ZipFileError.shortRead }
        return extra.zipUInt32(at: 0)
    }
}
