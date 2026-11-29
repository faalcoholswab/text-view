import Foundation
import ReaderCore
import XCTest

final class LibraryOrganizerTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    func testSmartReadingStatesAndFormat() {
        let unopened = book("Unopened")
        let opened = book("Opened", lastOpenedAt: now)
        let started = book("Started", format: .pdf)
        let finished = book("Finished", format: .pdf)
        let input = [unopened, opened, started, finished]
        let progress = [
            unopened.id: ReadingProgress(bookID: finished.id, byteOffset: 99, fraction: 1),
            started.id: ReadingProgress(bookID: started.id, byteOffset: 98, fraction: 0.989),
            finished.id: ReadingProgress(bookID: finished.id, byteOffset: 99, fraction: 0.99),
        ]
        XCTAssertEqual(LibraryOrganizer.books(input, in: .unread, progressByBookID: progress), [unopened])
        XCTAssertEqual(LibraryOrganizer.books(input, in: .reading, progressByBookID: progress), [opened, started])
        XCTAssertEqual(LibraryOrganizer.books(input, in: .finished, progressByBookID: progress), [finished])
        XCTAssertEqual(LibraryOrganizer.books(input, in: .format(.pdf)), [started, finished])
    }

    func testRecentUsesOpenDateWindowAndSortsNewestFirst() {
        let boundary = book("Boundary", lastOpenedAt: now.addingTimeInterval(-30 * 86_400))
        let older = book("Older", lastOpenedAt: now.addingTimeInterval(-30 * 86_400 - 1))
        let newest = book("Newest", lastOpenedAt: now)
        let future = book("Future", lastOpenedAt: now.addingTimeInterval(1))
        let unopened = book("Unopened")
        XCTAssertEqual(
            LibraryOrganizer.books([boundary, older, newest, future, unopened], in: .recent, now: now),
            [newest, boundary]
        )
    }

    func testMultiTagModesAndEmptySelection() {
        let a = UUID(), b = UUID()
        let both = book("Both", tags: [a, b])
        let one = book("One", tags: [b])
        let none = book("None")
        let input = [both, one, none]
        XCTAssertEqual(LibraryOrganizer.books(input, tagIDs: [a, a, b], tagMatch: .all), [both])
        XCTAssertEqual(LibraryOrganizer.books(input, tagIDs: [a, b], tagMatch: .any), [both, one])
        XCTAssertEqual(LibraryOrganizer.books(input, tagIDs: [], tagMatch: .any), input)
    }

    func testVaultScopeSeparatesAllQueriesAndSeriesCounts() {
        let folder = BookFolder(name: "Folder")
        let tag = UUID()
        let normal = book("Café", lastOpenedAt: now, folderID: folder.id, tags: [tag], series: "A Series")
        let hidden = book("CAFE vault", lastOpenedAt: now, folderID: folder.id, tags: [tag], series: "A Series", secret: true)
        let input = [hidden, normal]
        for collection in [LibraryOrganizer.SmartCollection.all, .reading, .recent, .format(.plainText)] {
            XCTAssertEqual(LibraryOrganizer.books(input, in: collection, tagIDs: [tag], search: " cafe ", now: now), [normal])
            XCTAssertEqual(
                LibraryOrganizer.books(input, in: collection, search: "cafe", scope: .vaultUnlocked, now: now), [hidden]
            )
        }
        XCTAssertEqual(LibraryOrganizer.books(input, search: "vault"), [])
        XCTAssertEqual(LibraryOrganizer.groupSeries(input), [.standalone(normal)])
        XCTAssertEqual(LibraryOrganizer.groupSeries(input, scope: .vaultUnlocked), [.standalone(hidden)])
        let tree = LibraryOrganizer.FolderTree([folder])
        XCTAssertEqual(tree.recursiveBookCount(in: folder.id, books: input), 1)
        XCTAssertEqual(tree.recursiveBookCount(in: folder.id, books: input, scope: .vaultUnlocked), 1)
        XCTAssertEqual(tree.recursiveBookCount(books: [normal], scope: .vaultUnlocked), 0)
    }

    func testSeriesGroupsWidthCaseAndWhitespaceAndOrdersVolumes() {
        let second = book("Volume B", series: "  Ｍoon\tSaga  ", index: 2)
        let noSeries = book("No series", series: " \t ")
        let single = book("A sole volume", series: "Other")
        let first = book("First", series: "moon saga", index: 1)
        let sameIndex = book("Volume A", series: "MOONSAGA", index: 2)
        let noIndex = book("A bonus", series: "MoOn\nSaga")
        let input = [second, noSeries, single, first, sameIndex, noIndex]
        XCTAssertEqual(LibraryOrganizer.groupSeries(input), [
            .series(key: "moonsaga", title: "Ｍoon Saga", volumes: [first, sameIndex, second, noIndex]),
            .standalone(noSeries),
            .standalone(single),
        ])
    }

    func testUnnumberedSeriesVolumesUseNaturalTitleOrderInLibraryAndReader() {
        let two = book("Volume 2", series: "Saga")
        let ten = book("Volume 10", series: "Saga")
        let books = [ten, two]

        XCTAssertEqual(LibraryOrganizer.groupSeries(books), [
            .series(key: "saga", title: "Saga", volumes: [two, ten]),
        ])
        XCTAssertEqual(BookNeighbors.around(two.id, in: books).next?.id, ten.id)
    }

    func testFolderMoveRejectsCyclesAndUnknownFolders() {
        let root = BookFolder(name: "Root")
        let child = BookFolder(name: "Child", parentID: root.id)
        let grandchild = BookFolder(name: "Grandchild", parentID: child.id)
        let tree = LibraryOrganizer.FolderTree([grandchild, child, root])
        XCTAssertFalse(tree.canMoveFolder(root.id, to: grandchild.id))
        XCTAssertFalse(tree.canMoveFolder(child.id, to: child.id))
        XCTAssertFalse(tree.canMoveFolder(child.id, to: UUID()))
        XCTAssertFalse(tree.canMoveFolder(UUID(), to: nil))
        XCTAssertTrue(tree.canMoveFolder(child.id, to: nil))
    }

    func testFolderMoveChecksTheDepthOfEveryDescendant() {
        var chain = [BookFolder(name: "Root")]
        for depth in 2...5 {
            chain.append(BookFolder(name: "Depth \(depth)", parentID: chain.last?.id))
        }
        let moving = BookFolder(name: "Moving")
        let child = BookFolder(name: "Moving child", parentID: moving.id)
        let tree = LibraryOrganizer.FolderTree(chain + [moving, child])
        XCTAssertTrue(tree.canMoveFolder(moving.id, to: chain[2].id))
        XCTAssertFalse(tree.canMoveFolder(moving.id, to: chain[3].id))
        XCTAssertTrue(tree.canMoveFolder(child.id, to: chain[3].id))
        XCTAssertFalse(tree.canMoveFolder(child.id, to: chain[4].id))
    }

    func testFolderBreadcrumbChildrenAndCascadeCounts() {
        let root = BookFolder(name: "Root")
        let alpha = BookFolder(name: "Alpha", parentID: root.id, sortOrder: 4)
        let bravo = BookFolder(name: "Bravo", parentID: root.id, sortOrder: 4)
        let zulu = BookFolder(name: "Zulu", parentID: root.id, sortOrder: 1)
        let grandchild = BookFolder(name: "Grandchild", parentID: alpha.id)
        let tree = LibraryOrganizer.FolderTree([bravo, zulu, root, grandchild, alpha])
        XCTAssertEqual(tree.children(), [root])
        XCTAssertEqual(tree.children(of: root.id), [zulu, alpha, bravo])
        XCTAssertEqual(tree.breadcrumb(for: grandchild.id), [root, alpha, grandchild])
        XCTAssertEqual(tree.descendants(of: root.id), [zulu, alpha, grandchild, bravo])
        let books = [book("Unfiled"), book("Direct", folderID: root.id), book("Nested", folderID: grandchild.id)]
        XCTAssertEqual(tree.recursiveBookCount(in: root.id, books: books), 2)
        XCTAssertEqual(tree.recursiveBookCount(in: alpha.id, books: books), 1)
        XCTAssertEqual(tree.recursiveBookCount(books: books), 3)
    }

    func testMalformedFolderCycleTerminates() {
        var a = BookFolder(name: "A")
        let b = BookFolder(name: "B", parentID: a.id)
        a.parentID = b.id
        let separate = BookFolder(name: "Separate")
        let tree = LibraryOrganizer.FolderTree([a, b, separate])
        XCTAssertEqual(tree.breadcrumb(for: a.id), [])
        XCTAssertEqual(tree.descendants(of: a.id), [b])
        XCTAssertFalse(tree.canMoveFolder(separate.id, to: a.id))
    }

    private func book(
        _ title: String, format: BookFormat = .plainText, lastOpenedAt: Date? = nil,
        folderID: UUID? = nil, tags: [UUID] = [], series: String? = nil, index: Double? = nil, secret: Bool = false
    ) -> Book {
        Book(title: title, format: format, relativePath: title, fileSizeBytes: 100, addedAt: now,
             lastOpenedAt: lastOpenedAt, folderID: folderID, tagIDs: tags, seriesTitle: series,
             seriesIndex: index, isSecretVault: secret)
    }
}
