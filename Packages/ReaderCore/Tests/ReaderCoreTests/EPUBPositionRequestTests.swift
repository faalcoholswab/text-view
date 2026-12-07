import ReaderCore
import XCTest

final class EPUBPositionRequestTests: XCTestCase {
    @MainActor
    func testResponseJustBeforeTwoSecondsSuppliesFinalPosition() async {
        let start = ContinuousClock.now
        let request = EPUBPositionRequest<Int>(startedAt: start)
        request.receive(90, at: start.advanced(by: .milliseconds(1999)))
        let position = await request.value()
        XCTAssertEqual(position, 90)
    }

    @MainActor
    func testResponseJustAfterTwoSecondsLeavesFallbackInPlace() async {
        let start = ContinuousClock.now
        let request = EPUBPositionRequest<Int>(startedAt: start)
        request.receive(90, at: start.advanced(by: .milliseconds(2001)))
        let position = await request.value()
        XCTAssertNil(position)
    }
}
