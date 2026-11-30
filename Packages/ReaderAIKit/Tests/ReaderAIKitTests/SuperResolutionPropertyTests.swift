import Foundation
import XCTest
@testable import ReaderAIKit

final class SuperResolutionPropertyTests: XCTestCase {
    func testTileWeightsCoverEachPixelIncludingTripleOverlaps() throws {
        for length in 1...32 {
            for tile in 2...16 {
                for overlap in 0...((tile - 1) / 2) {
                    let label = "length=\(length) tile=\(tile) overlap=\(overlap)"
                    let plan = try XCTUnwrap(SRTilePlanner.plan(imageWidth: length, imageHeight: 1,
                                                               tileWidth: tile, tileHeight: tile, overlap: overlap), label)
                    for scale in 1...2 {
                        let weights = plan.columnWeights(scale: scale)
                        var sums = Array(repeating: 0.0, count: length * scale)
                        for item in plan.tiles {
                            let rect = plan.outputRect(of: item, scale: scale)
                            guard rect.minX >= 0, rect.maxX <= sums.count else {
                                XCTFail("Tile out of bounds: \(label) scale=\(scale)")
                                continue
                            }
                            for index in 0..<rect.width {
                                let weight = Double(weights[item.column][index])
                                XCTAssertTrue((0...1).contains(weight), label)
                                sums[rect.minX + index] += weight
                            }
                        }
                        let maximumError = try XCTUnwrap(sums.map { abs($0 - 1) }.max())
                        XCTAssertLessThan(maximumError, 1e-5, "\(label) scale=\(scale)")
                    }
                }
            }
        }
    }

    func testReplacementEvictsOnlyTheOldestOtherEntriesThatMustMakeRoom() {
        for replaced in 1...4 {
            for oldest in 1...4 {
                for newest in 1...4 {
                    let entries = [
                        AIDiskCacheEntry(key: "newest", byteCount: newest, lastAccess: Date(timeIntervalSince1970: 3)),
                        AIDiskCacheEntry(key: "replaced", byteCount: replaced, lastAccess: Date(timeIntervalSince1970: 2)),
                        AIDiskCacheEntry(key: "oldest", byteCount: oldest, lastAccess: Date(timeIntervalSince1970: 1)),
                    ]
                    let capacity = 8
                    for incoming in 1...(capacity + 1) {
                        let plan = AIDiskCachePolicy(byteLimit: capacity).evictionPlan(for: entries, incomingBytes: incoming, replacing: "replaced")
                        let label = "oldest=\(oldest) newest=\(newest) replaced=\(replaced) incoming=\(incoming)"
                        XCTAssertEqual(plan.admitsIncoming, incoming <= capacity, label)
                        if incoming > capacity {
                            XCTAssertTrue(plan.evictedKeys.isEmpty, label)
                        } else if newest + oldest + incoming <= capacity {
                            XCTAssertEqual(plan.evictedKeys, [], label)
                            XCTAssertEqual(plan.bytesAfter, newest + oldest + incoming, label)
                        } else if newest + incoming <= capacity {
                            XCTAssertEqual(plan.evictedKeys, ["oldest"], label)
                            XCTAssertEqual(plan.bytesAfter, newest + incoming, label)
                        } else {
                            XCTAssertEqual(plan.evictedKeys, ["oldest", "newest"], label)
                            XCTAssertEqual(plan.bytesAfter, incoming, label)
                        }
                    }
                }
            }
        }
    }
}
