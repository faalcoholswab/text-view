import Foundation
import XCTest
@testable import ReaderCore

final class TextSpreadLayoutTests: XCTestCase {
    private let decoder = JSONDecoder()
    private let bookID = UUID(uuidString: "3B0F6C1E-7A2D-4E8B-9C11-5D4A2F8E6B70")!

    // MARK: Settings

    func testSettingsSavedBeforeSpreadsAndCurlDecodeUnchanged() throws {
        let saved = Data("""
            {"readingMode":"paged","text":{"fontSize":21,"writingDirection":"vertical"},
             "reader":{"pageTransition":"slide","pageTransitionRevision":1}}
            """.utf8)
        let decoded = try decoder.decode(ViewerSettings.self, from: saved)
        XCTAssertEqual(decoded.text.pageSpread, .off)
        XCTAssertEqual(decoded.text.fontSize, 21)
        XCTAssertEqual(decoded.text.writingDirection, .vertical)
        XCTAssertEqual(decoded.reader.pageTransition, .slide)
        XCTAssertEqual(ViewerSettings().text.pageSpread, .off)
    }

    func testSpreadAndCurlRoundTripAndUnknownValuesFallBack() throws {
        var settings = ViewerSettings()
        settings.text.pageSpread = .automatic
        settings.reader.pageTransition = .curl
        let encoded = try JSONEncoder().encode(settings)
        XCTAssertEqual(try decoder.decode(ViewerSettings.self, from: encoded), settings)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual((json["text"] as? [String: Any])?["pageSpread"] as? String, "automatic")
        XCTAssertEqual((json["reader"] as? [String: Any])?["pageTransition"] as? String, "curl")

        let odd = try decoder.decode(ViewerSettings.self, from: Data("""
            {"text":{"pageSpread":"always"},"reader":{"pageTransition":"curl"}}
            """.utf8))
        XCTAssertEqual(odd.text.pageSpread, .off)
        // Only the old slide default migrates; a curl choice without a revision stays.
        XCTAssertEqual(odd.reader.pageTransition, .curl)
    }

    func testABooksSpreadChoiceStaysWithTheBook() {
        var resolution = ViewerSettingsResolution(
            defaults: ViewerSettings(), layers: [.init(scope: .book(bookID), override: .init())]
        )
        var edited = resolution.effective
        edited.text.pageSpread = .automatic
        resolution.apply(edited)

        XCTAssertEqual(resolution.defaults.text.pageSpread, .off)
        XCTAssertEqual(resolution.effective.text.pageSpread, .automatic)
        XCTAssertEqual(resolution.layers[0].override.applied(to: ViewerSettings()).text.pageSpread, .automatic)

        var defaults = ViewerSettings()
        defaults.text.fontSize = 30
        let other = ViewerSettingsResolution(defaults: defaults, layers: resolution.layers)
        XCTAssertEqual(other.effective.text.fontSize, 30)
        XCTAssertEqual(other.effective.text.pageSpread, .automatic)
    }

    func testPresetsLeaveTheSpreadChoiceAlone() {
        var settings = ViewerSettings()
        settings.text.pageSpread = .automatic
        let applied = ReadingPreset.builtIns[0].applied(to: settings)
        XCTAssertEqual(applied.text.pageSpread, .automatic)
    }

    func testReduceMotionAndReducedPowerTurnInstantly() {
        typealias Transition = ViewerSettings.ReaderBehavior.PageTransition
        for transition in Transition.allCases {
            XCTAssertEqual(transition.resolved(reduceMotion: true, reducedPower: false), .instant)
            XCTAssertEqual(transition.resolved(reduceMotion: false, reducedPower: true), .instant)
            XCTAssertEqual(transition.resolved(reduceMotion: false, reducedPower: false), transition)
        }
    }

    // MARK: Columns

    private func columns(_ mode: ViewerSettings.Text.PageSpread, width: Double, landscape: Bool = true,
                         margin: Double = 20, fontSize: Double = 18) -> TextSpreadLayout.Columns {
        TextSpreadLayout.columns(mode, width: width, landscape: landscape, horizontalMargin: margin, fontSize: fontSize)
    }

    func testSinglePagesKeepTheReadersMarginAndCenterLongLines() {
        XCTAssertEqual(columns(.off, width: 400), .init(count: 1, leadingMargin: 20, columnWidth: 360, gutter: 0))
        XCTAssertEqual(columns(.off, width: 1200), .init(count: 1, leadingMargin: 240, columnWidth: 720, gutter: 0))
        XCTAssertEqual(columns(.off, width: 50), .init(count: 1, leadingMargin: 3, columnWidth: 44, gutter: 0))
    }

    func testALandscapeIPadShowsTwoEqualColumnsWithEvenMargins() {
        let spread = columns(.automatic, width: 1180)
        XCTAssertEqual(spread, .init(count: 2, leadingMargin: 20, columnWidth: 550, gutter: 40))
        XCTAssertEqual(spread.columnX(1), 610)
        XCTAssertEqual(1180 - spread.columnX(1) - spread.columnWidth, spread.leadingMargin)
    }

    func testPortraitLargeTextOffAndNarrowScreensShowOnePage() {
        XCTAssertEqual(columns(.automatic, width: 1180, landscape: false).count, 1)
        XCTAssertEqual(columns(.automatic, width: 1180, fontSize: 28).count, 1)
        XCTAssertEqual(columns(.off, width: 1180).count, 1)
        XCTAssertEqual(columns(.automatic, width: 500, fontSize: 10).count, 1)
    }

    func testOrientationComesFromTheWholeReaderNotTheTextArea() {
        // A portrait iPad Pro: the text area between the bars can be wider than it is tall, but
        // the reader is portrait.
        let landscape = TextSpreadLayout.isLandscape(readerWidth: 1024, readerHeight: 1366)
        XCTAssertFalse(landscape)
        XCTAssertEqual(columns(.automatic, width: 1024, landscape: landscape).count, 1)
        XCTAssertTrue(TextSpreadLayout.isLandscape(readerWidth: 1366, readerHeight: 1024))
        XCTAssertFalse(TextSpreadLayout.isLandscape(readerWidth: 1000, readerHeight: 1000))
        XCTAssertFalse(TextSpreadLayout.isLandscape(readerWidth: .nan, readerHeight: 10))
    }

    func testASpreadNeedsTwoColumnsOfTheMinimumWidth() {
        // Two 22 em columns of 18 pt plus two 20 pt margins and a 40 pt gutter.
        XCTAssertEqual(TextSpreadLayout.minimumSpreadWidth(horizontalMargin: 20, fontSize: 18), 872)
        let fits = columns(.automatic, width: 872)
        XCTAssertEqual(fits.count, 2)
        XCTAssertEqual(fits.columnWidth, 22 * 18)
        XCTAssertEqual(columns(.automatic, width: 871).count, 1)
    }

    func testSpreadColumnsNeverTouchOrGrowPastTheLongestLine() {
        XCTAssertEqual(columns(.automatic, width: 1180, margin: 0).gutter, 36)
        XCTAssertEqual(columns(.automatic, width: 2000), .init(count: 2, leadingMargin: 120, columnWidth: 760, gutter: 240))
    }

    // MARK: Turning screens

    func testScreensFollowTheWindowsPairing() {
        XCTAssertEqual(SpreadPaging.leadingPage(showing: 9, pagesPerScreen: 2, pairing: 0), 8)
        XCTAssertEqual(SpreadPaging.leadingPage(showing: 9, pagesPerScreen: 2, pairing: 1), 9)
        XCTAssertEqual(SpreadPaging.leadingPage(showing: 8, pagesPerScreen: 2, pairing: 1), 7)
        XCTAssertEqual(SpreadPaging.leadingPage(showing: 9, pagesPerScreen: 1, pairing: 1), 9)
        XCTAssertEqual(SpreadPaging.pairing(endingWith: 7), 1)
        XCTAssertEqual(SpreadPaging.leadingPage(showing: 6, pagesPerScreen: 2, pairing: SpreadPaging.pairing(endingWith: 7)), 5)
        XCTAssertEqual(SpreadPaging.pairing(firstBookPage: 41), 1)
        XCTAssertTrue(SpreadPaging.screen(from: 4, pagesPerScreen: 2, shows: 5))
        XCTAssertFalse(SpreadPaging.screen(from: 4, pagesPerScreen: 2, shows: 6))
        XCTAssertFalse(SpreadPaging.screen(from: 4, pagesPerScreen: 1, shows: 5))
    }

    func testSinglePageTurnsStepOnePage() {
        let pages = { (page: Int) in page >= 0 && page < 5 }
        XCTAssertEqual(SpreadPaging.turn(from: 3, direction: 1, pagesPerScreen: 1, hasPreceding: true,
                                         hasFollowing: true, hasPage: pages), .show(4))
        XCTAssertEqual(SpreadPaging.turn(from: 4, direction: 1, pagesPerScreen: 1, hasPreceding: true,
                                         hasFollowing: true, hasPage: pages), .adjacentWindow)
        XCTAssertEqual(SpreadPaging.turn(from: 0, direction: -1, pagesPerScreen: 1, hasPreceding: true,
                                         hasFollowing: true, hasPage: pages), .adjacentWindow)
    }

    /// A book of `pages` pages read through windows of at most `windowPages` pages, as the
    /// reader loads them: forward from the window's first page, backward ending where the
    /// current one starts, or from the page a turn names. Returns the book pages of each screen.
    private func read(pages: Int, windowPages: Int, forward: Bool, limit: Int = 200) -> [[Int]] {
        struct Window { var start: Int; var count: Int; var pairing = 0; var leading = 0 }
        func window(from start: Int) -> Window {
            Window(start: start, count: min(windowPages, pages - start))
        }
        func window(endingAt end: Int) -> Window {
            let start = max(0, end - windowPages)
            var shown = Window(start: start, count: end - start)
            shown.pairing = SpreadPaging.pairing(endingWith: shown.count)
            shown.leading = SpreadPaging.leadingPage(showing: shown.count - 1, pagesPerScreen: 2, pairing: shown.pairing)
            return shown
        }
        var shown = forward ? window(from: 0) : window(endingAt: pages)
        var screens: [[Int]] = []
        func record() {
            screens.append((shown.leading..<(shown.leading + 2)).filter { $0 < shown.count }.map { shown.start + $0 })
        }
        record()
        for _ in 0..<limit {
            let turn = SpreadPaging.turn(
                from: shown.leading, direction: forward ? 1 : -1, pagesPerScreen: 2,
                hasPreceding: shown.start > 0, hasFollowing: shown.start + shown.count < pages,
                hasPage: { $0 >= 0 && $0 < shown.count }
            )
            switch turn {
            case let .show(leading): shown.leading = leading
            case .adjacentWindow:
                if forward {
                    guard shown.start + shown.count < pages else { return screens }
                    shown = window(from: shown.start + shown.count)
                } else {
                    guard shown.start > 0 else { return screens }
                    shown = window(endingAt: shown.start)
                }
            case let .followingWindow(from): shown = window(from: shown.start + from)
            case let .precedingWindow(endingAt): shown = window(endingAt: shown.start + endingAt)
            case .restartPairing:
                shown.pairing = 0
                shown.leading = 0
            }
            record()
        }
        XCTFail("the reader never reached the end")
        return screens
    }

    func testReadingForwardAcrossWindowsShowsEveryPageOnceInWholeSpreads() {
        // A window holds at least one spread.
        for pages in 1...30 {
            for windowPages in 2...7 {
                let screens = read(pages: pages, windowPages: windowPages, forward: true)
                XCTAssertEqual(screens.flatMap { $0 }, Array(0..<pages), "\(pages) pages, windows of \(windowPages)")
                // Only the book's last page may stand alone.
                for screen in screens.dropLast() where pages > 1 {
                    XCTAssertEqual(screen.count, 2, "\(pages) pages, windows of \(windowPages): \(screens)")
                }
            }
        }
    }

    func testReadingBackwardAcrossWindowsShowsEveryPageInWholeSpreads() {
        for pages in 2...30 {
            for windowPages in 2...7 {
                let screens = read(pages: pages, windowPages: windowPages, forward: false)
                let label = "\(pages) pages, windows of \(windowPages): \(screens)"
                // Every spread is whole; reading back to the start ends on page 0, which only
                // stands alone when the book's first window has a single page before the next spread.
                XCTAssertTrue(screens.dropLast().allSatisfy { $0.count == 2 }, label)
                XCTAssertTrue(screens.last == [0, 1] || screens.last == [0], label)
                // Screens move back by a whole spread; only at the book's start can the first
                // spread restart from page 0 and show page 1 again.
                for (later, earlier) in zip(screens, screens.dropFirst()) {
                    let step = later[0] - earlier[0]
                    XCTAssertTrue(step == 2 || (step == 1 && earlier.first == 0), label)
                }
                XCTAssertEqual(Set(screens.flatMap { $0 }), Set(0..<pages), label)
            }
        }
    }

    /// Read-aloud speaks every page in order, from a window ending at `startEnd` (as a turn back
    /// opened it) or from the book's start; windows load as the reader does. Returns the screens.
    private func speak(pages: Int, windowPages: Int, startEnd: Int?) -> [(page: Int, screen: [Int])] {
        struct Window { var start: Int; var count: Int; var pairing = 0 }
        var shown: Window
        if let startEnd {
            let start = max(0, startEnd - windowPages)
            shown = Window(start: start, count: startEnd - start)
            shown.pairing = SpreadPaging.pairing(endingWith: shown.count)
        } else {
            shown = Window(start: 0, count: min(windowPages, pages))
        }
        var screens: [(page: Int, screen: [Int])] = []
        for page in shown.start..<pages {
            // A word past the window is the next window's, loaded from where this one ends.
            if page >= shown.start + shown.count {
                shown = Window(start: shown.start + shown.count, count: min(windowPages, pages - shown.start - shown.count))
            }
            var reloads = 0
            while true {
                let follow = SpreadPaging.follow(
                    page: page - shown.start, pagesPerScreen: 2, pairing: shown.pairing,
                    hasFollowing: shown.start + shown.count < pages, hasPage: { $0 >= 0 && $0 < shown.count }
                )
                if case let .followingWindow(from) = follow {
                    reloads += 1
                    XCTAssertLessThan(reloads, 2, "a reload must fill the spread")
                    let start = shown.start + from
                    shown = Window(start: start, count: min(windowPages, pages - start))
                    continue
                }
                guard case let .show(leading) = follow else { XCTFail("\(follow)"); return screens }
                screens.append((page, (leading..<(leading + 2)).filter { $0 < shown.count }.map { shown.start + $0 }))
                break
            }
        }
        return screens
    }

    func testReadAloudReloadsASpreadTheWindowCannotFill() {
        for pages in 2...30 {
            for windowPages in 2...7 {
                for startEnd in [nil, min(pages, windowPages + 1)] {
                    let label = "\(pages) pages, windows of \(windowPages), from \(String(describing: startEnd))"
                    for (page, screen) in speak(pages: pages, windowPages: windowPages, startEnd: startEnd) {
                        XCTAssertTrue(screen.contains(page), "\(label): page \(page) on \(screen)")
                        // Only the book's last page may stand alone.
                        if screen.count == 1 { XCTAssertEqual(page, pages - 1, "\(label): page \(page) alone") }
                    }
                }
            }
        }
        XCTAssertEqual(
            SpreadPaging.follow(page: 4, pagesPerScreen: 2, pairing: 0, hasFollowing: true, hasPage: { $0 < 5 }),
            .followingWindow(from: 4)
        )
        XCTAssertEqual(
            SpreadPaging.follow(page: 4, pagesPerScreen: 2, pairing: 0, hasFollowing: false, hasPage: { $0 < 5 }),
            .show(4)
        )
        XCTAssertEqual(
            SpreadPaging.follow(page: 4, pagesPerScreen: 1, pairing: 0, hasFollowing: true, hasPage: { $0 < 5 }),
            .show(4)
        )
    }

    func testIndexedWindowsHoldWholeSpreads() {
        XCTAssertEqual(SpreadPaging.alignedWindow(firstPage: 41, lastPage: 52, bookPageCount: 100), 40...53)
        XCTAssertEqual(SpreadPaging.alignedWindow(firstPage: 40, lastPage: 53, bookPageCount: 100), 40...53)
        XCTAssertEqual(SpreadPaging.alignedWindow(firstPage: 96, lastPage: 98, bookPageCount: 99), 96...98)
        XCTAssertEqual(SpreadPaging.alignedWindow(firstPage: 0, lastPage: 0, bookPageCount: 1), 0...0)
        XCTAssertTrue(SpreadPaging.isAligned(firstPage: 40, lastPage: 53, bookPageCount: 100))
        XCTAssertTrue(SpreadPaging.isAligned(firstPage: 96, lastPage: 98, bookPageCount: 99))
        XCTAssertFalse(SpreadPaging.isAligned(firstPage: 41, lastPage: 52, bookPageCount: 100))
        XCTAssertFalse(SpreadPaging.isAligned(firstPage: 40, lastPage: 52, bookPageCount: 100))
    }

    // MARK: Page curl

    /// Each strip's two edges on screen (x, depth), from its pose as the UIKit layer applies it.
    private func edges(_ geometry: PageCurlGeometry, _ poses: [PageCurlGeometry.StripPose], _ index: Int)
        -> (left: (x: Double, z: Double), right: (x: Double, z: Double)) {
        let span = geometry.strip(index)
        let pose = poses[index]
        let length = pose.scale * (span.upperBound - span.lowerBound)
        if geometry.liftsRightEdge {
            let anchor = (x: span.lowerBound + pose.offset, z: pose.depth)
            return (anchor, (anchor.x + length * cos(pose.angle), anchor.z + length * sin(pose.angle)))
        }
        let anchor = (x: span.upperBound + pose.offset, z: pose.depth)
        return ((anchor.x - length * cos(pose.angle), anchor.z - length * sin(pose.angle)), anchor)
    }

    func testAnUnturnedPageLiesFlat() {
        for lifts in [true, false] {
            let geometry = PageCurlGeometry(width: 800, stripCount: 32, liftsRightEdge: lifts)
            for pose in geometry.poses(progress: 0) {
                XCTAssertEqual(pose.offset, 0, accuracy: 1e-9)
                XCTAssertEqual(pose.depth, 0, accuracy: 1e-9)
                XCTAssertEqual(pose.angle, 0, accuracy: 1e-9)
                XCTAssertEqual(pose.scale, 1, accuracy: 1e-9)
            }
            XCTAssertEqual(geometry.reach(progress: 0), 0)
        }
    }

    func testStripsStayJoinedWhileThePageCurls() {
        for lifts in [true, false] {
            let geometry = PageCurlGeometry(width: 800, stripCount: 32, liftsRightEdge: lifts)
            for progress in stride(from: 0.05, through: 0.95, by: 0.15) {
                let poses = geometry.poses(progress: progress)
                for index in 0..<(geometry.stripCount - 1) {
                    let here = edges(geometry, poses, index).right
                    let next = edges(geometry, poses, index + 1).left
                    XCTAssertEqual(here.x, next.x, accuracy: 1e-6)
                    XCTAssertEqual(here.z, next.z, accuracy: 1e-6)
                }
                XCTAssertTrue(poses.contains { $0.depth > 0 }, "the page lifts at \(progress)")
            }
        }
    }

    func testTheEdgeAwayFromTheLiftStaysDownUntilTheCurlReachesIt() {
        let geometry = PageCurlGeometry(width: 800, stripCount: 32, liftsRightEdge: true)
        let poses = geometry.poses(progress: 0.3)
        XCTAssertEqual(poses[0], .init(offset: 0, depth: 0, angle: 0, scale: 1))
        XCTAssertTrue(poses[31].showsBack)
        XCTAssertLessThan(edges(geometry, poses, 31).right.x, 800)
    }

    func testAFinishedCurlHasLeftThePage() {
        let right = PageCurlGeometry(width: 800, stripCount: 32, liftsRightEdge: true)
        let rightPoses = right.poses(progress: 1)
        for index in 0..<right.stripCount {
            let strip = edges(right, rightPoses, index)
            XCTAssertLessThanOrEqual(max(strip.left.x, strip.right.x), 1e-6)
        }
        let left = PageCurlGeometry(width: 800, stripCount: 32, liftsRightEdge: false)
        let leftPoses = left.poses(progress: 1)
        for index in 0..<left.stripCount {
            let strip = edges(left, leftPoses, index)
            XCTAssertGreaterThanOrEqual(min(strip.left.x, strip.right.x), 800 - 1e-6)
        }
        XCTAssertEqual(right.reach(progress: 1), 800, accuracy: 1e-9)
    }

    func testTheTwoDirectionsMirrorEachOther() {
        let right = PageCurlGeometry(width: 640, stripCount: 20, liftsRightEdge: true)
        let left = PageCurlGeometry(width: 640, stripCount: 20, liftsRightEdge: false)
        let rightPoses = right.poses(progress: 0.45)
        let leftPoses = left.poses(progress: 0.45)
        for index in 0..<20 {
            let mirrored = rightPoses[19 - index]
            XCTAssertEqual(leftPoses[index].offset, -mirrored.offset, accuracy: 1e-9)
            XCTAssertEqual(leftPoses[index].depth, mirrored.depth, accuracy: 1e-9)
            XCTAssertEqual(leftPoses[index].angle, -mirrored.angle, accuracy: 1e-9)
            XCTAssertEqual(leftPoses[index].scale, mirrored.scale, accuracy: 1e-9)
        }
        XCTAssertEqual(right.drawingOrder.last, 19)
        XCTAssertEqual(left.drawingOrder.last, 0)
    }
}
