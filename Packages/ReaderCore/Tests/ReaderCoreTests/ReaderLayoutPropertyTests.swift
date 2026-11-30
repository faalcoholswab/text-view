import Foundation
import ReaderCore
import XCTest

final class ReaderLayoutPropertyTests: XCTestCase {
    func testColumnGeometryConservesWidthAndHonorsSpreadPolicy() throws {
        try readerPropertyCases(seed: 0x951a_2ea1, count: 350) { random, _ in
            let font = Double(random.int(8...55)), margin = Double(random.int(0...90))
            let landscape = random.int(0...1) == 0
            let minimum = 44 * font + 4 * max(font, margin)
            let width = random.int(0...1) == 0 ? Double(random.int(44...3000)) : minimum + Double(random.int(-2...2))
            for mode in ViewerSettings.Text.PageSpread.allCases {
                let columns = TextSpreadLayout.columns(mode, width: width, landscape: landscape,
                                                       horizontalMargin: margin, fontSize: font)
                let count = landscape && mode == .automatic && width >= minimum ? 2 : 1
                let label = "\(mode), width=\(width), font=\(font), margin=\(margin), landscape=\(landscape)"
                try requireReaderProperty(columns.count == count, label)
                let farEdge = columns.columnX(count - 1) + columns.columnWidth
                try requireReaderProperty(abs(width - farEdge - columns.leadingMargin) < 1e-8
                                          && columns.columnWidth <= 760 && columns.leadingMargin >= 0, label)
                try requireReaderProperty(count == 1 ? columns.gutter == 0 && columns.columnWidth >= 44
                                          : columns.columnWidth >= min(760, 22 * font) && columns.gutter >= 2 * max(font, margin), label)
            }
        }
    }

    func testIndexedSpreadWindowsAreSmallestWholeSpreadSupersets() throws {
        try readerPropertyCases(seed: 0xd44b_c050, count: 400) { random, _ in
            let count = random.int(1...400)
            let first = random.int(0...(count - 1)), last = random.int(first...(count - 1))
            let spreads = stride(from: 0, to: count, by: 2).map { $0...min($0 + 1, count - 1) }
            let touching = spreads.filter { $0.overlaps(first...last) }
            let expected = try XCTUnwrap(touching.first).lowerBound...XCTUnwrap(touching.last).upperBound
            let actual = SpreadPaging.alignedWindow(firstPage: first, lastPage: last, bookPageCount: count)
            try requireReaderProperty(actual == expected, "book=\(count) requested=\(first)...\(last) actual=\(actual)")
            try requireReaderProperty(SpreadPaging.isAligned(firstPage: first, lastPage: last, bookPageCount: count)
                                      == (expected == first...last), "alignment classifier disagrees")
        }
    }

    func testCurlStripsRemainJoinedAndMirrorAcrossReaderSizedPages() throws {
        try readerPropertyCases(seed: 0xc071_fa57, count: 170) { random, _ in
            let width = Double(random.int(80...2400))
            let count = random.int(1...65)
            let right = PageCurlGeometry(width: width, stripCount: count, liftsRightEdge: true)
            let left = PageCurlGeometry(width: width, stripCount: count, liftsRightEdge: false)
            let elapsed = Double(random.int(0...1000)) / 1000
            let poses = right.poses(progress: elapsed), mirror = left.poses(progress: elapsed)
            var previousEnd: (Double, Double)?
            let span = width / Double(count)
            for (index, pose) in poses.enumerated() {
                let opposite = mirror[count - index - 1]
                let x = Double(index) * span + pose.offset
                try requireReaderProperty(abs(opposite.offset + pose.offset) < 1e-8 && abs(opposite.depth - pose.depth) < 1e-8
                                          && abs(opposite.angle + pose.angle) < 1e-8 && abs(opposite.scale - pose.scale) < 1e-8,
                                          "width=\(width) strips=\(count) progress=\(elapsed) strip=\(index)")
                if let (endX, endZ) = previousEnd {
                    try requireReaderProperty(abs(x - endX) < 1e-8 && abs(pose.depth - endZ) < 1e-8, "disjoined strips")
                }
                previousEnd = (x + span * pose.scale * cos(pose.angle), pose.depth + span * pose.scale * sin(pose.angle))
            }
            let reach = right.reach(progress: elapsed)
            try requireReaderProperty(reach >= 0 && reach <= width && abs(right.reach(progress: 1) - width) < 1e-8,
                                      "revealed width escaped page")
            let narrow = PageCurlGeometry(width: Double(random.int(1...79)), stripCount: count, liftsRightEdge: true)
            let narrowReach = narrow.reach(progress: elapsed)
            try requireReaderProperty(narrowReach >= 0 && narrowReach <= narrow.width && narrow.reach(progress: 1) == narrow.width,
                                      "narrow page width=\(narrow.width) progress=\(elapsed)")
        }
    }

    func testPDFCropContainsInkAndProtectedBoundsEvenWithRotationAndGroups() throws {
        try readerPropertyCases(seed: 0xfa51_1c21, count: 180) { random, _ in
            let count = random.int(1...10)
            var pages: [PDFMarginCropMath.Page?] = []
            var contents: [(CGRect, CGRect)] = []
            for _ in 0..<count {
                let box = CGRect(x: random.int(-20...20), y: random.int(-20...20), width: 128, height: 256)
                let x = CGFloat(random.int(1...5)) / 16, y = CGFloat(random.int(1...5)) / 16
                let ink = CGRect(x: x, y: y, width: 0.25, height: 0.375)
                let physicalInk = CGRect(x: box.minX + x * box.width, y: box.minY + y * box.height,
                                         width: ink.width * box.width, height: ink.height * box.height)
                let protected = CGRect(x: box.maxX - 16, y: box.maxY - 32, width: 8, height: 16)
                let rotation = random.int(-4...4) * 90
                let measured = random.int(0...4) != 0
                pages.append(measured ? .init(box: box, rotation: rotation, rasterInk: ink, protectedBounds: protected) : nil)
                contents.append((box, physicalInk.union(protected)))
            }
            for mode in ViewerSettings.PDF.MarginCropMode.allCases {
                let crops = PDFMarginCropMath.crops(for: mode, pages: pages)
                for index in pages.indices {
                    let blocked = mode == .off || pages[index] == nil
                        || (mode == .uniform && pages.contains { $0 == nil })
                        || (mode == .oddEven && pages.indices.contains { $0 % 2 == index % 2 && pages[$0] == nil })
                    if blocked {
                        try requireReaderProperty(crops[index] == nil, "unmeasured page must not be clipped: \(mode) \(index)")
                    } else {
                        let (box, content) = contents[index]
                        let cropped = crops[index]?.bounds ?? box
                        try requireReaderProperty(box.contains(cropped) && cropped.contains(content),
                                                  "mode=\(mode), page=\(index), cropped=\(cropped), content=\(content)")
                        if mode == .perPage {
                            try requireReaderProperty(cropped == content, "per-page crop did not hug content")
                        }
                    }
                }
            }
        }
    }

    func testComicCompletionDependsOnCurrentFinalSlotAndVisibleBitmap() throws {
        try readerPropertyCases(seed: 0xc011_ee29, count: 170) { random, _ in
            let count = random.int(1...100)
            let ratios: [Double?] = (0..<count).map { _ in random.int(0...3) == 0 ? 2 : nil }
            let spreads = random.int(0...1) == 0, cover = random.int(0...1) == 0
            for direction in [ComicReadingDirection.leftToRight, .rightToLeft, .vertical] {
                let plan = ComicSpreadPlanner(pageCount: count, aspectRatios: ratios, spreads: spreads,
                                              coverPageAlone: cover, widePageAlone: true, direction: direction)
                let last = try XCTUnwrap(plan.slots.last)
                let expectedAnchor = try XCTUnwrap(last.pages.min())
                let flattened = plan.slots.flatMap(\.pages).sorted()
                try requireReaderProperty(flattened == Array(0..<count) && last.pages.contains(count - 1),
                                          "layout did not partition the comic")
                let clip = CGRect(x: 0, y: 0, width: 20, height: 20)
                for overlap in [0.0, 0.5, 1.0, 5.0] {
                    let page = CGRect(x: 20 - overlap, y: 0, width: 20, height: 20)
                    let observed = plan.visibleFinalPageAnchor(screenPages: last.pages, lastPageFrame: page, clip: clip)
                    try requireReaderProperty(observed == (overlap > 0.5 ? expectedAnchor : nil),
                                              "\(direction), count=\(count), overlap=\(overlap)")
                    try requireReaderProperty(plan.visibleFinalPageAnchor(screenPages: last.pages + [-1],
                                                                         lastPageFrame: page, clip: clip) == nil,
                                              "stale slot finished the comic")
                }
            }
        }
    }

    func testPDFEndRequiresFinalEdgeAndNontrivialVisibleArea() throws {
        for x in [-8.0, -7.0, 0.0, 7.0, 8.0] {
            for bottom in [-1.0, 0.0, 1.0, 2.0, 7.0, 8.0, 9.0] {
                let page = CGRect(x: x, y: bottom - 8, width: 8, height: 8)
                let clip = CGRect(x: 0, y: 0, width: 8, height: 8)
                let visible = abs(x) < 7 && bottom > 1 && bottom <= 8
                try requireReaderProperty(PDFPageEnd.isVisible(lastPage: page, viewport: clip) == visible,
                                          "last page offset \(x), bottom=\(bottom)")
            }
        }
    }
}
