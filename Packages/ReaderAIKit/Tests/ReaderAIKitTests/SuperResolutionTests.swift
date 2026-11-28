import XCTest
@testable import ReaderAIKit

final class SuperResolutionTests: XCTestCase {
    // MARK: Tile planning

    func testAxisStartsCoverTheImageWithTheRequestedOverlap() {
        for (length, tile, overlap) in [(1_000, 256, 32), (257, 256, 16), (513, 128, 24), (4_000, 512, 64), (300, 64, 8)] {
            let starts = SRTilePlanner.axisStarts(length: length, tile: tile, overlap: overlap)
            XCTAssertEqual(starts.first, 0)
            XCTAssertEqual(starts.last, length - tile)
            for (left, right) in zip(starts, starts.dropFirst()) {
                XCTAssertGreaterThan(right, left)
                XCTAssertGreaterThanOrEqual(left + tile - right, overlap, "\(length) \(tile) \(overlap)")
            }
            // One tile fewer could not span the image with that overlap.
            XCTAssertLessThan((starts.count - 2) * (tile - overlap) + tile, length)
        }
        XCTAssertEqual(SRTilePlanner.axisStarts(length: 200, tile: 256, overlap: 32), [0])
        XCTAssertEqual(SRTilePlanner.axisStarts(length: 256, tile: 256, overlap: 32), [0])
    }

    func testPlanTilesStayInsideTheImageAndSmallImagesUseOnePartialTile() throws {
        let plan = try XCTUnwrap(SRTilePlanner.plan(imageWidth: 700, imageHeight: 1_100, tileWidth: 256, tileHeight: 256, overlap: 32))
        XCTAssertEqual(plan.tiles.count, plan.columnCount * plan.rowCount)
        for tile in plan.tiles {
            XCTAssertEqual(tile.input.width, 256)
            XCTAssertEqual(tile.input.height, 256)
            XCTAssertLessThanOrEqual(tile.input.maxX, 700)
            XCTAssertLessThanOrEqual(tile.input.maxY, 1_100)
        }
        let small = try XCTUnwrap(SRTilePlanner.plan(imageWidth: 100, imageHeight: 300, tileWidth: 256, tileHeight: 256, overlap: 32))
        XCTAssertEqual(small.columnStarts, [0])
        XCTAssertEqual(small.tiles.first?.input, AIPixelRect(x: 0, y: 0, width: 100, height: 256))
        XCTAssertEqual(small.tiles.last?.input, AIPixelRect(x: 0, y: 44, width: 100, height: 256))
        XCTAssertNil(SRTilePlanner.plan(imageWidth: 0, imageHeight: 10, tileWidth: 256, tileHeight: 256, overlap: 0))
        // Overlap is capped below half a tile.
        XCTAssertEqual(SRTilePlanner.plan(imageWidth: 900, imageHeight: 900, tileWidth: 64, tileHeight: 64, overlap: 60)?.overlap, 31)
    }

    func testWeightsSumToOneAtEveryOutputPixel() throws {
        // The last case packs three tiles over the same pixels.
        for (width, height, tile, overlap, scale) in [(700, 300, 256, 32, 1), (300, 220, 64, 8, 2), (456, 456, 256, 100, 1)] {
            let plan = try XCTUnwrap(SRTilePlanner.plan(imageWidth: width, imageHeight: height, tileWidth: tile, tileHeight: tile, overlap: overlap))
            let columns = plan.columnWeights(scale: scale)
            let rows = plan.rowWeights(scale: scale)
            var sums = [Double](repeating: 0, count: width * scale * height * scale)
            for item in plan.tiles {
                let rect = plan.outputRect(of: item, scale: scale)
                for y in 0..<rect.height {
                    for x in 0..<rect.width {
                        sums[(rect.minY + y) * width * scale + rect.minX + x] += Double(columns[item.column][x] * rows[item.row][y])
                    }
                }
            }
            let worst = sums.map { abs($0 - 1) }.max() ?? 1
            XCTAssertLessThan(worst, 1e-5, "\(width)×\(height) tile \(tile) overlap \(overlap) ×\(scale)")
        }
    }

    func testWeightsAreOneOutsideOverlapsAndRampAcrossThem() {
        let starts = SRTilePlanner.axisStarts(length: 1_000, tile: 256, overlap: 32)
        let weights = SRFeathering.axisWeights(starts: starts, tileLength: 256, totalLength: 1_000)
        XCTAssertEqual(weights.count, starts.count)
        // The image borders keep full weight.
        XCTAssertEqual(weights[0][0], 1)
        XCTAssertEqual(weights[weights.count - 1][255], 1)
        // Inside the second tile, away from both neighbours, it alone draws the pixel.
        let shared = starts[0] + 256 - starts[1]
        XCTAssertGreaterThanOrEqual(shared, 32)
        XCTAssertEqual(weights[1][shared + 10], 1, accuracy: 1e-6)
        // Across the whole first overlap the incoming tile's weight rises monotonically from
        // near 0 to near 1 while the outgoing one falls by the same amount.
        let rising = (0..<shared).map { weights[1][$0] }
        XCTAssertLessThan(rising[0], 0.05)
        XCTAssertGreaterThan(rising[shared - 1], 0.95)
        XCTAssertEqual(rising, rising.sorted())
        for offset in 0..<shared {
            XCTAssertEqual(weights[0][starts[1] + offset] + rising[offset], 1, accuracy: 1e-6)
        }
    }

    // MARK: Blending

    private func image(width: Int, height: Int) -> [UInt8] {
        var generator = SplitMix(seed: 7)
        return (0..<(width * height * 4)).map { _ in UInt8(truncatingIfNeeded: generator.next()) }
    }

    /// Stand-in model: nearest-neighbour upscale of one tile, plus a constant `bias`.
    private func upscale(_ source: [UInt8], width: Int, rect: AIPixelRect, scale: Int, bias: Int = 0) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: rect.width * scale * rect.height * scale * 4)
        for y in 0..<(rect.height * scale) {
            for x in 0..<(rect.width * scale) {
                let from = ((rect.minY + y / scale) * width + rect.minX + x / scale) * 4
                let to = (y * rect.width * scale + x) * 4
                for channel in 0..<4 { out[to + channel] = UInt8(clamping: Int(source[from + channel]) + bias) }
            }
        }
        return out
    }

    private func blend(width: Int, height: Int, tile: Int, overlap: Int, scale: Int,
                       model: (SRTile) -> [UInt8]) throws -> [UInt8] {
        let plan = try XCTUnwrap(SRTilePlanner.plan(imageWidth: width, imageHeight: height, tileWidth: tile, tileHeight: tile, overlap: overlap))
        let columns = plan.columnWeights(scale: scale)
        let rows = plan.rowWeights(scale: scale)
        var canvas = SRBlendCanvas(width: width * scale, height: height * scale)
        for row in 0..<plan.rowCount {
            for item in plan.tiles(inRow: row) {
                let rect = plan.outputRect(of: item, scale: scale)
                try canvas.add(model(item), bytesPerRow: rect.width * 4, at: rect,
                               columnWeights: columns[item.column], rowWeights: rows[item.row])
            }
            canvas.finalizeRows(before: plan.finalOutputRows(afterTileRow: row, scale: scale))
        }
        return canvas.finish()
    }

    func testBlendingConsistentTilesReproducesTheWholeImageExactly() throws {
        let width = 300, height = 220, scale = 2
        let source = image(width: width, height: height)
        let blended = try blend(width: width, height: height, tile: 64, overlap: 8, scale: scale) {
            upscale(source, width: width, rect: $0.input, scale: scale)
        }
        let whole = upscale(source, width: width, rect: AIPixelRect(x: 0, y: 0, width: width, height: height), scale: scale)
        XCTAssertEqual(blended.count, whole.count)
        XCTAssertEqual(zip(blended, whole).map { abs(Int($0) - Int($1)) }.max(), 0)
    }

    func testInconsistentTilesFadeAcrossSeamsInsteadOfStepping() throws {
        // A flat grey page; alternate tiles come back 40 levels brighter, as a model's tone drifts.
        let width = 200, height = 120, scale = 2, bias = 40
        let flat = [UInt8](repeating: 100, count: width * height * 4)
        let blended = try blend(width: width, height: height, tile: 64, overlap: 16, scale: scale) { item in
            upscale(flat, width: width, rect: item.input, scale: scale, bias: (item.row + item.column) % 2 == 0 ? 0 : bias)
        }
        let outWidth = width * scale
        var largestStep = 0
        for y in 0..<(height * scale) {
            for x in 1..<outWidth {
                let left = Int(blended[(y * outWidth + x - 1) * 4])
                let right = Int(blended[(y * outWidth + x) * 4])
                largestStep = max(largestStep, abs(left - right))
            }
        }
        for x in 0..<outWidth {
            for y in 1..<(height * scale) {
                let up = Int(blended[((y - 1) * outWidth + x) * 4])
                let down = Int(blended[(y * outWidth + x) * 4])
                largestStep = max(largestStep, abs(up - down))
            }
        }
        // Hard tile edges would step by the full bias; fading across the overlap (38 or more
        // output pixels here) spreads it to about one level per pixel.
        XCTAssertLessThanOrEqual(largestStep, 3)
        XCTAssertTrue(blended.allSatisfy { (100...140).contains($0) })
    }

    func testCanvasRejectsFinalizedRowsAndMismatchedBuffers() {
        var canvas = SRBlendCanvas(width: 8, height: 8)
        let weights = [Float](repeating: 1, count: 4)
        let rect = AIPixelRect(x: 0, y: 4, width: 4, height: 4)
        XCTAssertThrowsError(try canvas.add([UInt8](repeating: 0, count: 10), bytesPerRow: 16, at: rect,
                                            columnWeights: weights, rowWeights: weights)) {
            XCTAssertEqual($0 as? SRBlendError, .sizeMismatch)
        }
        canvas.finalizeRows(before: 6)
        XCTAssertThrowsError(try canvas.add([UInt8](repeating: 0, count: 64), bytesPerRow: 16, at: rect,
                                            columnWeights: weights, rowWeights: weights)) {
            XCTAssertEqual($0 as? SRBlendError, .tileOutOfRange)
        }
        XCTAssertThrowsError(try canvas.add([UInt8](repeating: 0, count: 64), bytesPerRow: 16,
                                            at: AIPixelRect(x: 6, y: 6, width: 4, height: 2),
                                            columnWeights: weights, rowWeights: weights))
    }

    // MARK: Disk cache policy

    private func entry(_ key: String, _ megabytes: Int, _ age: TimeInterval) -> AIDiskCacheEntry {
        AIDiskCacheEntry(key: key, byteCount: megabytes * 1_024 * 1_024, lastAccess: Date(timeIntervalSince1970: 1_000_000 - age))
    }

    func testEvictionRemovesLeastRecentlyUsedUntilTheIncomingFileFits() {
        let policy = AIDiskCachePolicy.superResolution
        XCTAssertEqual(policy.byteLimit, 512 * 1_024 * 1_024)
        let entries = [entry("new", 200, 10), entry("old", 200, 500), entry("mid", 100, 100)]
        let plan = policy.evictionPlan(for: entries, incomingBytes: 30 * 1_024 * 1_024)
        XCTAssertEqual(plan.evictedKeys, ["old"])
        XCTAssertTrue(plan.admitsIncoming)
        XCTAssertEqual(plan.bytesAfter, 330 * 1_024 * 1_024)
        let none = policy.evictionPlan(for: entries)
        XCTAssertEqual(none.evictedKeys, [])
        let big = policy.evictionPlan(for: entries, incomingBytes: 400 * 1_024 * 1_024)
        XCTAssertEqual(big.evictedKeys, ["old", "mid", "new"])
        XCTAssertEqual(big.bytesAfter, 400 * 1_024 * 1_024)
    }

    func testOversizedFileIsRefusedAndReplacedEntryIsNotDoubleCounted() {
        let policy = AIDiskCachePolicy(byteLimit: 100)
        let plan = policy.evictionPlan(for: [AIDiskCacheEntry(key: "a", byteCount: 50, lastAccess: .distantPast)], incomingBytes: 101)
        XCTAssertFalse(plan.admitsIncoming)
        XCTAssertEqual(plan.evictedKeys, [])
        let replacing = policy.evictionPlan(
            for: [AIDiskCacheEntry(key: "a", byteCount: 60, lastAccess: .distantPast),
                  AIDiskCacheEntry(key: "b", byteCount: 30, lastAccess: .distantFuture)],
            incomingBytes: 70, replacing: "a"
        )
        XCTAssertEqual(replacing.evictedKeys, [])
        XCTAssertEqual(replacing.bytesAfter, 100)
    }

    // MARK: Lanes and gating

    func testLanesFollowMemoryAndThermalState() {
        let gigabyte: UInt64 = 1_024 * 1_024 * 1_024
        XCTAssertEqual(SRLanePolicy.lanes(physicalMemory: 4 * gigabyte), 1)
        XCTAssertEqual(SRLanePolicy.lanes(physicalMemory: 5_700 * 1_024 * 1_024), 2)
        XCTAssertEqual(SRLanePolicy.lanes(physicalMemory: 8 * gigabyte), 2)
        func decide(_ thermal: AIThermalLevel, lowPower: Bool = false, pressure: Bool = false, memory: UInt64 = 8 * gigabyte) -> SRWorkGate.Decision {
            SRWorkGate.decide(thermal: thermal, lowPowerMode: lowPower, memoryPressure: pressure, physicalMemory: memory)
        }
        XCTAssertEqual(decide(.nominal), .run(lanes: 2))
        XCTAssertEqual(decide(.nominal, memory: 3 * gigabyte), .run(lanes: 1))
        XCTAssertEqual(decide(.fair), .run(lanes: 1))
        XCTAssertEqual(decide(.serious), .paused(.thermal))
        XCTAssertEqual(decide(.critical), .paused(.thermal))
        XCTAssertEqual(decide(.nominal, lowPower: true), .paused(.lowPower))
        XCTAssertEqual(decide(.nominal, pressure: true), .paused(.memoryPressure))
        XCTAssertLessThan(AIThermalLevel.fair, .serious)
    }

    func testEnhancementOnlyForFullResolutionPagesMagnifiedOnScreen() {
        let screen = AISize(width: 1_290, height: 2_796)
        XCTAssertTrue(SRApplicability.shouldEnhance(source: AISize(width: 800, height: 1_200), decoded: AISize(width: 800, height: 1_200),
                                                    viewport: screen, fitsWidthOnly: false))
        // Downsampled to the screen already.
        XCTAssertFalse(SRApplicability.shouldEnhance(source: AISize(width: 3_000, height: 4_500), decoded: AISize(width: 1_290, height: 1_935),
                                                     viewport: screen, fitsWidthOnly: false))
        // Reduced-power decoding (smaller than the source) is left alone.
        XCTAssertFalse(SRApplicability.shouldEnhance(source: AISize(width: 800, height: 1_200), decoded: AISize(width: 600, height: 900),
                                                     viewport: screen, fitsWidthOnly: false))
        let size = SRApplicability.outputSize(decoded: AISize(width: 800, height: 1_200), modelScale: 4, viewport: screen,
                                              fitsWidthOnly: false, maxPixels: 12_000_000)
        // Never more than the screen needs: 1290 / 800 = 1.6125.
        XCTAssertEqual(size.width, 1_290)
        XCTAssertEqual(size.height, 1_935)
        let capped = SRApplicability.outputSize(decoded: AISize(width: 800, height: 1_200), modelScale: 2, viewport: AISize(width: 4_000, height: 6_000),
                                                fitsWidthOnly: false, maxPixels: 1_000_000)
        XCTAssertLessThanOrEqual(capped.width * capped.height, 1_000_000)
    }

    // MARK: Lane limiter

    func testLimiterQueuesBeyondItsLanesAndCancelsWaiters() async {
        let limiter = AILaneLimiter(lanes: 1)
        let first = await limiter.acquire()
        XCTAssertTrue(first)
        let waiter = Task { await limiter.acquire() }
        while await limiter.waiting == 0 { await Task.yield() }
        let cancelled = Task { await limiter.acquire() }
        while await limiter.waiting < 2 { await Task.yield() }
        cancelled.cancel()
        let cancelledResult = await cancelled.value
        XCTAssertFalse(cancelledResult)
        await limiter.release()
        let waiterResult = await waiter.value
        XCTAssertTrue(waiterResult)
        let busy = await limiter.busy
        XCTAssertEqual(busy, 1)
    }

    func testRaisingLanesWakesWaiters() async {
        let limiter = AILaneLimiter(lanes: 1)
        _ = await limiter.acquire()
        let waiter = Task { await limiter.acquire() }
        while await limiter.waiting == 0 { await Task.yield() }
        await limiter.setLanes(2)
        let result = await waiter.value
        XCTAssertTrue(result)
        let busy = await limiter.busy
        XCTAssertEqual(busy, 2)
    }
}

/// Deterministic pseudo-random bytes for test images.
struct SplitMix {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}
