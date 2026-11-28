import CZlib
import Foundation

enum ZipFixture {
    enum Descriptor {
        case none, unsigned, signed
    }

    struct Entry {
        var name: [UInt8]
        var plain: Data
        var method: UInt16
        var flags: UInt16 = 0
        var host: UInt8 = 3
        var attributes: UInt32 = 0
        var descriptor: Descriptor = .none
        var compressed: Data?
        var declaredSize: UInt64?
        var declaredCompressedSize: UInt64?
        var declaredCRC: UInt32?
        var localName: [UInt8]?
        var localFlags: UInt16?
        var localMethod: UInt16?
        var localCRC: UInt32?
        var localSize: UInt32?
        var centralExtra = Data()
        var localExtra = Data()
        var disk: UInt16 = 0
        var zip64 = false

        init(_ name: String, _ plain: Data = Data(), method: UInt16 = 0) {
            self.name = Array(name.utf8)
            self.plain = plain
            self.method = method
        }
    }

    static func make(
        _ entries: [Entry],
        zip64: Bool = false,
        declaredCount: UInt16? = nil,
        disk: UInt16 = 0,
        comment: Data = Data()
    ) throws -> Data {
        var archive = Data()
        var central = Data()
        for entry in entries {
            let offset = UInt64(archive.count)
            let payload: Data
            if let compressed = entry.compressed { payload = compressed }
            else if entry.method == 8 { payload = try deflate(entry.plain) }
            else { payload = entry.plain }
            let size = entry.declaredSize ?? UInt64(entry.plain.count)
            let compressedSize = entry.declaredCompressedSize ?? UInt64(payload.count)
            let crc = entry.declaredCRC ?? checksum(entry.plain)
            let descriptor = entry.descriptor != .none
            let flags = entry.flags | (descriptor ? 8 : 0)
            let version: UInt16 = entry.zip64 ? 45 : 20
            let localName = entry.localName ?? entry.name
            let localExtra = entry.zip64
                ? extra(tag: 1, data: wideFields(descriptor ? 0 : size, descriptor ? 0 : compressedSize)) + entry.localExtra
                : entry.localExtra
            let centralExtra = entry.zip64
                ? extra(tag: 1, data: wideFields(size, compressedSize, offset)) + entry.centralExtra
                : entry.centralExtra

            archive.le32(0x04034b50)
            archive.le16(version)
            archive.le16(entry.localFlags ?? flags)
            archive.le16(entry.localMethod ?? entry.method)
            archive.le32(0) // DOS date/time
            archive.le32(entry.localCRC ?? (descriptor ? 0 : crc))
            archive.le32(entry.zip64 ? .max : descriptor ? 0 : UInt32(compressedSize))
            archive.le32(entry.localSize ?? (entry.zip64 ? .max : descriptor ? 0 : UInt32(size)))
            archive.le16(UInt16(localName.count))
            archive.le16(UInt16(localExtra.count))
            archive.append(contentsOf: localName)
            archive.append(localExtra)
            archive.append(payload)
            if descriptor {
                if entry.descriptor == .signed { archive.le32(0x08074b50) }
                archive.le32(crc)
                if entry.zip64 {
                    archive.le64(compressedSize)
                    archive.le64(size)
                } else {
                    archive.le32(UInt32(compressedSize))
                    archive.le32(UInt32(size))
                }
            }

            central.le32(0x02014b50)
            central.le16((UInt16(entry.host) << 8) | version)
            central.le16(version)
            central.le16(flags)
            central.le16(entry.method)
            central.le32(0)
            central.le32(crc)
            central.le32(entry.zip64 ? .max : UInt32(compressedSize))
            central.le32(entry.zip64 ? .max : UInt32(size))
            central.le16(UInt16(entry.name.count))
            central.le16(UInt16(centralExtra.count))
            central.le16(0) // comment length
            central.le16(entry.disk)
            central.le16(0) // internal attributes
            central.le32(entry.attributes)
            central.le32(entry.zip64 ? .max : UInt32(offset))
            central.append(contentsOf: entry.name)
            central.append(centralExtra)
        }
        let centralOffset = archive.count
        archive.append(central)
        let count = declaredCount ?? UInt16(entries.count)
        if zip64 {
            let zip64Offset = UInt64(archive.count)
            archive.le32(0x06064b50)
            archive.le64(44)
            archive.le16(45)
            archive.le16(45)
            archive.le32(0)
            archive.le32(0)
            archive.le64(UInt64(count))
            archive.le64(UInt64(count))
            archive.le64(UInt64(central.count))
            archive.le64(UInt64(centralOffset))
            archive.le32(0x07064b50)
            archive.le32(0)
            archive.le64(zip64Offset)
            archive.le32(1)
        }
        archive.le32(0x06054b50)
        archive.le16(disk)
        archive.le16(0)
        archive.le16(zip64 ? .max : count)
        archive.le16(zip64 ? .max : count)
        archive.le32(zip64 ? .max : UInt32(central.count))
        archive.le32(zip64 ? .max : UInt32(centralOffset))
        archive.le16(UInt16(comment.count))
        archive.append(comment)
        return archive
    }

    static func unicodePath(_ path: String, original: [UInt8], validCRC: Bool = true) -> Data {
        var field = Data([1])
        field.le32(checksum(Data(original)) ^ (validCRC ? 0 : 1))
        field.append(contentsOf: path.utf8)
        return extra(tag: 0x7075, data: field)
    }

    static func asiUnix(mode: UInt16) -> Data {
        var body = Data()
        body.le16(mode)
        body.le32(0) // SizDev
        body.le16(0) // UID
        body.le16(0) // GID
        var field = Data()
        field.le32(checksum(body))
        field.append(body)
        return extra(tag: 0x756e, data: field)
    }

    private static func wideFields(_ fields: UInt64...) -> Data {
        var data = Data()
        for field in fields { data.le64(field) }
        return data
    }

    private static func extra(tag: UInt16, data: Data) -> Data {
        var field = Data()
        field.le16(tag)
        field.le16(UInt16(data.count))
        field.append(data)
        return field
    }

    private static func checksum(_ bytes: Data) -> UInt32 {
        bytes.withUnsafeBytes { raw in
            UInt32(crc32(0, raw.bindMemory(to: UInt8.self).baseAddress, uInt(raw.count)))
        }
    }

    static func deflate(_ bytes: Data) throws -> Data {
        var stream = z_stream()
        guard archivekit_deflate_init(&stream, -15) == Z_OK else { throw FixtureError.deflate }
        defer { _ = deflateEnd(&stream) }
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var result = Data()
        try bytes.withUnsafeBytes { raw in
            stream.next_in = UnsafeMutablePointer(mutating: raw.bindMemory(to: UInt8.self).baseAddress)
            stream.avail_in = uInt(raw.count)
            defer { stream.next_in = nil }
            while true {
                let status = buffer.withUnsafeMutableBufferPointer { output in
                    stream.next_out = output.baseAddress
                    stream.avail_out = uInt(output.count)
                    let status = CZlib.deflate(&stream, Z_FINISH)
                    stream.next_out = nil
                    result.append(output.baseAddress!, count: output.count - Int(stream.avail_out))
                    return status
                }
                if status == Z_STREAM_END { return }
                guard status == Z_OK else { throw FixtureError.deflate }
            }
        }
        return result
    }

    enum FixtureError: Error { case deflate }
}

private extension Data {
    mutating func le16(_ value: UInt16) {
        append(UInt8(truncatingIfNeeded: value))
        append(UInt8(truncatingIfNeeded: value >> 8))
    }

    mutating func le32(_ value: UInt32) {
        le16(UInt16(truncatingIfNeeded: value))
        le16(UInt16(truncatingIfNeeded: value >> 16))
    }

    mutating func le64(_ value: UInt64) {
        le32(UInt32(truncatingIfNeeded: value))
        le32(UInt32(truncatingIfNeeded: value >> 32))
    }
}
