import Foundation
import XCTest
@testable import TransferKit

final class TransferKitTests: XCTestCase {
    func testAcceptsConfiguredExtensionAndExactSizeLimit() {
        let policy = UploadPolicy(allowedExtensions: [".TXT"], maxBytes: 100)
        XCTAssertTrue(policy.accepts(fileName: "첫 장.tXt", sizeBytes: 100))
        XCTAssertFalse(policy.accepts(fileName: "첫 장.tXt", sizeBytes: 101))
        XCTAssertFalse(policy.accepts(fileName: "첫 장.tXt.exe", sizeBytes: 100))
        XCTAssertFalse(policy.accepts(fileName: "첫 장", sizeBytes: 100))
    }

    func testPolicyRejectsPathsInsteadOfBasenames() {
        let policy = UploadPolicy(allowedExtensions: ["txt"], maxBytes: 100)
        XCTAssertFalse(policy.accepts(fileName: "../book.txt", sizeBytes: 1))
        XCTAssertFalse(policy.accepts(fileName: "..\\book.txt", sizeBytes: 1))
        XCTAssertFalse(policy.accepts(fileName: "/\u{301}book.txt", sizeBytes: 1))
    }

    func testPolicyRejectsASCIIControlsAndEmptyOrOverlongBasenames() {
        let policy = UploadPolicy(allowedExtensions: ["txt"], maxBytes: 100)
        for name in ["bad\nname.txt", "bad\tname.txt", "bad\0name.txt", "bad\u{7F}name.txt", "", ".txt"] {
            XCTAssertFalse(policy.accepts(fileName: name, sizeBytes: 1))
        }
        let atLimit = String(repeating: "가", count: 83) + "ab.txt"
        XCTAssertEqual(atLimit.utf8.count, 255)
        XCTAssertTrue(policy.accepts(fileName: atLimit, sizeBytes: 1))
        XCTAssertFalse(policy.accepts(fileName: "a" + atLimit, sizeBytes: 1))
    }

    func testPlaceholderDoesNotClaimToListen() async throws {
        let policy = UploadPolicy(allowedExtensions: ["txt"], maxBytes: 100)
        let server: any WiFiTransferServer = UnimplementedWiFiTransferServer(uploadPolicy: policy)
        XCTAssertEqual(server.uploadPolicy, policy)

        do {
            try await server.start()
            XCTFail("The placeholder must not report a successful start")
        } catch let error as TransferServerError {
            XCTAssertEqual(error, .notImplemented)
        }
        let afterStart = await server.state
        XCTAssertEqual(afterStart, .stopped)

        await server.stop()
        let afterStop = await server.state
        XCTAssertEqual(afterStop, .stopped)
    }

    func testStopInvalidatesPendingStartBeforeItCanPublishListening() async throws {
        let (entered, enteredSignal) = AsyncStream<Void>.makeStream()
        let (released, releaseSignal) = AsyncStream<Void>.makeStream()
        let address = try XCTUnwrap(URL(string: "http://example.test"))
        let policy = UploadPolicy(allowedExtensions: ["txt"], maxBytes: 100)
        let server: any WiFiTransferServer = UnimplementedWiFiTransferServer(uploadPolicy: policy, prepareAddress: {
            enteredSignal.yield(())
            enteredSignal.finish()
            var release = released.makeAsyncIterator()
            _ = await release.next()
            return address
        })
        let start = Task {
            defer { enteredSignal.finish() }
            try await server.start()
        }
        var ready = entered.makeAsyncIterator()
        guard await ready.next() != nil else {
            XCTFail("Startup never reached the suspension point")
            try await start.value
            return
        }
        await server.stop()
        await server.stop()
        let beforeRelease = await server.state
        XCTAssertEqual(beforeRelease, .stopped)

        releaseSignal.yield(())
        releaseSignal.finish()
        do {
            try await start.value
            XCTFail("The invalidated start must not publish its address")
        } catch let error as TransferServerError {
            XCTAssertEqual(error, .startInvalidated)
        }
        let afterRelease = await server.state
        XCTAssertEqual(afterRelease, .stopped)

        try await server.start()
        let restarted = await server.state
        XCTAssertEqual(restarted, .listening(address: address))
        await server.stop()
        let finalState = await server.state
        XCTAssertEqual(finalState, .stopped)
    }
}
