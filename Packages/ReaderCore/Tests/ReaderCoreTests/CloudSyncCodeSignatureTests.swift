import Foundation
import XCTest
@testable import ReaderCore

final class CloudSyncCodeSignatureTests: XCTestCase {
    private let arm64: Int32 = 0x0100_000c
    private let arm64e: Int32 = 2
    private let appID = "ABCDE12345.com.local.textview"
    private let container = "iCloud.com.local.textview"

    // MARK: Builders

    private func be32(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (24 - 8 * $0)) } }
    private func le32(_ value: UInt32) -> [UInt8] { be32(value).reversed() }

    private func der(_ tag: UInt8, _ body: [UInt8]) -> [UInt8] {
        let length: [UInt8] = body.count < 0x80
            ? [UInt8(body.count)] : [0x82, UInt8(body.count >> 8), UInt8(body.count & 0xff)]
        return [tag] + length + body
    }

    private func derString(_ text: String) -> [UInt8] { der(0x0c, Array(text.utf8)) }
    private func derStrings(_ texts: [String]) -> [UInt8] { der(0x30, texts.flatMap(derString)) }

    private func derEntitlements(applicationID: String? = nil, containers: [String]? = nil) -> [UInt8] {
        let pairs: [(String, [UInt8])] = [
            ("application-identifier", derString(applicationID ?? appID)),
            ("aps-environment", derString("development")),
            ("com.apple.developer.icloud-container-identifiers", derStrings(containers ?? [container])),
            ("com.apple.developer.icloud-services", derStrings(["CloudKit", "CloudDocuments"])),
            ("get-task-allow", der(0x01, [0xff])),
        ]
        let dictionary = der(0xb0, pairs.flatMap { der(0x30, derString($0.0) + $0.1) })
        return der(0x70, der(0x02, [1]) + dictionary)
    }

    private func xmlEntitlements(containers: [String]? = nil) -> [UInt8] {
        let plist: [String: Any] = [
            "application-identifier": appID,
            "aps-environment": "development",
            "com.apple.developer.icloud-container-identifiers": containers ?? [container],
            "com.apple.developer.icloud-services": ["CloudKit", "CloudDocuments"],
            "get-task-allow": true,
        ]
        let data = try! PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        return [UInt8](data)
    }

    private func blob(_ magic: UInt32, _ payload: [UInt8]) -> [UInt8] {
        be32(magic) + be32(UInt32(8 + payload.count)) + payload
    }

    private func superBlob(flags: UInt32, der: [UInt8]?, xml: [UInt8]?) -> [UInt8] {
        let directory = blob(0xfade_0c02, be32(0x0002_0400) + be32(flags) + [UInt8](repeating: 0, count: 32))
        var slots: [(UInt32, [UInt8])] = [(0, directory)]
        if let xml { slots.append((5, blob(0xfade_7171, xml))) }
        if let der { slots.append((7, blob(0xfade_7172, der))) }
        var offset = 12 + slots.count * 8
        var index: [UInt8] = []
        var body: [UInt8] = []
        for (slot, bytes) in slots {
            index += be32(slot) + be32(UInt32(offset))
            body += bytes
            offset += bytes.count
        }
        return be32(0xfade_0cc0) + be32(UInt32(offset)) + be32(UInt32(slots.count)) + index + body
    }

    /// A thin 64-bit Mach-O whose only load command is `LC_CODE_SIGNATURE`.
    private func machO(
        subtype: Int32 = 0, flags: UInt32 = 0, der: [UInt8]?, xml: [UInt8]? = nil, signatureSizeDelta: Int = 0
    ) -> [UInt8] {
        let signature = superBlob(flags: flags, der: der, xml: xml)
        let dataOffset: UInt32 = 64
        var bytes = le32(0xfeed_facf) + le32(UInt32(bitPattern: arm64)) + le32(UInt32(bitPattern: subtype))
            + le32(2) + le32(1) + le32(16) + le32(0) + le32(0)
        bytes += le32(0x1d) + le32(16) + le32(dataOffset) + le32(UInt32(signature.count + signatureSizeDelta))
        bytes += [UInt8](repeating: 0, count: Int(dataOffset) - bytes.count)
        return bytes + signature
    }

    private func fat(_ slices: [(Int32, [UInt8])]) -> [UInt8] {
        var header = be32(0xcafe_babe) + be32(UInt32(slices.count))
        var offset = 4096
        var body: [UInt8] = []
        for (subtype, slice) in slices {
            header += be32(UInt32(bitPattern: arm64)) + be32(UInt32(bitPattern: subtype))
                + be32(UInt32(offset)) + be32(UInt32(slice.count)) + be32(12)
            let padded = slice + [UInt8](repeating: 0, count: 4096 - slice.count % 4096)
            body += padded
            offset += padded.count
        }
        return header + [UInt8](repeating: 0, count: 4096 - header.count) + body
    }

    private func read(_ bytes: [UInt8], subtype: Int32 = 0) -> Result<CloudSyncCodeSignature.Entitlements, CloudSyncCodeSignature.Failure> {
        CloudSyncCodeSignature.entitlements(executable: Data(bytes), cpuType: arm64, cpuSubtype: subtype)
    }

    // MARK: Tests

    func testReadsDistributionSignedEntitlements() throws {
        let entitlements = try read(machO(der: derEntitlements(), xml: xmlEntitlements())).get()
        XCTAssertEqual(entitlements.applicationIdentifier, appID)
        XCTAssertEqual(entitlements.iCloudServices, ["CloudKit", "CloudDocuments"])
        XCTAssertEqual(entitlements.iCloudContainers, [container])
        XCTAssertEqual(entitlements.apsEnvironment, "development")
        XCTAssertEqual(entitlements.getTaskAllow, true)
        XCTAssertNil(entitlements.teamIdentifier)
        XCTAssertNil(entitlements.betaReportsActive)
        XCTAssertEqual(try read(machO(der: derEntitlements())).get(), entitlements)
    }

    func testRejectsAdHocAndLinkerSignatures() {
        XCTAssertEqual(read(machO(flags: 0x2, der: derEntitlements())), .failure(.adHocSignature))
        XCTAssertEqual(read(machO(flags: 0x2_0000, der: derEntitlements())), .failure(.adHocSignature))
    }

    func testRequiresDEREntitlementsAndAgreeingXML() {
        XCTAssertEqual(read(machO(der: nil, xml: xmlEntitlements())), .failure(.missingDEREntitlements))
        XCTAssertEqual(
            read(machO(der: derEntitlements(), xml: xmlEntitlements(containers: ["iCloud.other"]))),
            .failure(.entitlementsMismatch)
        )
        var corrupt = derEntitlements()
        corrupt[corrupt.count - 1] = 0x7f
        corrupt.removeLast(2)
        XCTAssertEqual(read(machO(der: corrupt)), .failure(.malformedEntitlements))
    }

    func testEveryReadStaysInsideTheSignature() {
        let image = machO(der: derEntitlements())
        XCTAssertEqual(read(Array(image.dropLast(10))), .failure(.malformed))
        XCTAssertEqual(read(machO(der: derEntitlements(), signatureSizeDelta: -20)), .failure(.malformed))
        XCTAssertEqual(read(Array(image.prefix(20))), .failure(.malformed))
        XCTAssertEqual(read([0, 1, 2]), .failure(.notMachO))
    }

    func testPicksTheRunningSliceOfAUniversalBinary() throws {
        let plain = machO(subtype: 0, der: derEntitlements(applicationID: "ABCDE12345.plain"))
        let authenticated = machO(subtype: arm64e, der: derEntitlements())
        let universal = fat([(0, plain), (arm64e, authenticated)])
        XCTAssertEqual(try read(universal, subtype: arm64e).get().applicationIdentifier, appID)
        // Capability bits in the running header's subtype do not change the slice.
        XCTAssertEqual(try read(universal, subtype: Int32(bitPattern: 0x8000_0002)).get().applicationIdentifier, appID)
        XCTAssertEqual(try read(universal, subtype: 0).get().applicationIdentifier, "ABCDE12345.plain")
        XCTAssertEqual(read(universal, subtype: 1), .failure(.noMatchingSlice))
        XCTAssertEqual(read(plain, subtype: arm64e), .failure(.noMatchingSlice))
    }
}
