import Foundation
import XCTest
@testable import ReaderCore

final class ViewerSettingsSeriesLayerTests: XCTestCase {
    private typealias Placement = ViewerSettingsLayerLifecycle.BookPlacement
    private let bookID = UUID(uuidString: "0B1D2C3E-4F50-4A61-8B72-93A4B5C6D7E8")!
    private let otherBookID = UUID(uuidString: "1C2D3E4F-5061-4A72-9B83-A4B5C6D7E8F9")!
    private let folderID = UUID(uuidString: "2D3E4F50-6172-4B83-8C94-B5C6D7E8F90A")!

    private func override(_ edit: (inout ViewerSettings) -> Void) -> ViewerSettingsOverride {
        var edited = ViewerSettings()
        edit(&edited)
        return ViewerSettingsOverride(capturing: edited, over: ViewerSettings())
    }

    // MARK: Which layers a book has

    func testABooksSeriesComesBeforeItsFolderAndBothBeforeTheBook() {
        XCTAssertEqual(
            ViewerSettingsScope.layers(bookID: bookID, seriesTitle: "One  Piece", folderID: folderID),
            [.series(LibraryOrganizer.normalizedSeriesTitle("one piece")), .book(bookID)]
        )
        XCTAssertEqual(
            ViewerSettingsScope.layers(bookID: bookID, seriesTitle: "   ", folderID: folderID),
            [.folder(folderID), .book(bookID)]
        )
        XCTAssertEqual(ViewerSettingsScope.layers(bookID: bookID, seriesTitle: nil, folderID: nil), [.book(bookID)])
    }

    func testFolderStorageKeysRoundTripAndBookKeysStayAsBefore() {
        XCTAssertEqual(ViewerSettingsScope(storageKey: ViewerSettingsScope.folder(folderID).storageKey), .folder(folderID))
        XCTAssertEqual(ViewerSettingsScope.book(bookID).storageKey, "book:" + bookID.uuidString)
        XCTAssertNil(ViewerSettingsScope(storageKey: "folder:not-a-uuid"))
    }

    // MARK: Resolution order

    func testTheBookWinsOverItsSeriesWhichWinsOverTheDefault() {
        var defaults = ViewerSettings()
        defaults.text.fontSize = 16
        defaults.text.letterSpacing = 0.01
        defaults.theme = .sepia
        let series = override { $0.text.fontSize = 20; $0.text.lineHeightMultiple = 2 }
        let book = override { $0.text.fontSize = 24 }
        let resolution = ViewerSettingsResolution(defaults: defaults, layers: [
            .init(scope: .series("onepiece"), override: series), .init(scope: .book(bookID), override: book),
        ])
        let shown = resolution.effective
        XCTAssertEqual(shown.text.fontSize, 24)
        XCTAssertEqual(shown.text.lineHeightMultiple, 2)
        XCTAssertEqual(shown.text.letterSpacing, 0.01)
        XCTAssertEqual(shown.theme, .sepia)
        XCTAssertEqual(resolution.inherited.text.fontSize, 20)
    }

    func testEditsInTheSeriesScopeLandInTheSeriesLayer() {
        var resolution = ViewerSettingsResolution(defaults: ViewerSettings(), layers: [
            .init(scope: .folder(folderID), override: .init()),
        ])
        var edited = resolution.effective
        edited.comic.readingDirection = .rightToLeft
        resolution.apply(edited)
        XCTAssertEqual(resolution.layers[0].override.applied(to: ViewerSettings()).comic.readingDirection, .rightToLeft)
        XCTAssertEqual(resolution.defaults, ViewerSettings())
    }

    func testWideningMovesTheBooksFieldsIntoTheSeriesOrDropsThem() {
        let series = override { $0.text.fontSize = 20 }
        let book = override { $0.text.lineHeightMultiple = 2.5 }
        let start = ViewerSettingsResolution(defaults: ViewerSettings(), layers: [
            .init(scope: .series("onepiece"), override: series), .init(scope: .book(bookID), override: book),
        ])

        var kept = start
        kept.removeEditedLayer(keepingChanges: true)
        XCTAssertEqual(kept.layers.map(\.scope), [.series("onepiece")])
        XCTAssertEqual(kept.effective, start.effective)

        var dropped = start
        dropped.removeEditedLayer(keepingChanges: false)
        XCTAssertEqual(dropped.effective.text.lineHeightMultiple, ViewerSettings.Text.defaultLineHeightMultiple)
        XCTAssertEqual(dropped.effective.text.fontSize, 20)

        kept.removeEditedLayer(keepingChanges: true)
        XCTAssertTrue(kept.layers.isEmpty)
        XCTAssertEqual(kept.defaults.text.fontSize, 20)
        XCTAssertEqual(kept.defaults.text.lineHeightMultiple, 2.5)
    }

    func testSavingTheSeriesAsTheDefaultKeepsWhatItShows() {
        var resolution = ViewerSettingsResolution(defaults: ViewerSettings(), layers: [
            .init(scope: .series("onepiece"), override: override { $0.text.fontSize = 20 }),
        ])
        let shown = resolution.effective
        resolution.promoteEditedLayerToDefaults()
        XCTAssertEqual(resolution.effective, shown)
        XCTAssertEqual(resolution.defaults.text.fontSize, 20)
        XCTAssertTrue(resolution.layers[0].override.isEmpty)
    }

    // MARK: Lifecycle

    private let onePiece = ViewerSettingsScope.series("onepiece").storageKey

    func testALayerNoBookUsesIsRemoved() {
        let folder = ViewerSettingsScope.folder(folderID).storageKey
        let gone = ViewerSettingsScope.book(otherBookID).storageKey
        let plan = ViewerSettingsLayerLifecycle.plan(
            layers: [onePiece: [bookID], folder: [bookID], gone: []],
            books: [Placement(bookID: bookID, seriesTitle: nil, folderID: nil)]
        )
        XCTAssertEqual(plan.removals, [onePiece, folder, gone])
        XCTAssertTrue(plan.moves.isEmpty)
    }

    func testASeriesLayerFollowsItsBooksToARenamedSeries() {
        let books = [
            Placement(bookID: bookID, seriesTitle: "One Piece (Color)", folderID: nil),
            Placement(bookID: otherBookID, seriesTitle: "one piece  (color)", folderID: folderID),
        ]
        let plan = ViewerSettingsLayerLifecycle.plan(layers: [onePiece: [bookID, otherBookID]], books: books)
        let renamed = ViewerSettingsScope.series(LibraryOrganizer.normalizedSeriesTitle("One Piece (Color)")).storageKey
        XCTAssertEqual(plan.moves, [onePiece: renamed])
        XCTAssertEqual(plan.members[renamed], [bookID, otherBookID])
        XCTAssertTrue(plan.removals.isEmpty)
    }

    func testASeriesLayerIsDroppedWhenItsBooksSplitOrMeetAnotherLayer() {
        let split = ViewerSettingsLayerLifecycle.plan(layers: [onePiece: [bookID, otherBookID]], books: [
            Placement(bookID: bookID, seriesTitle: "Naruto", folderID: nil),
            Placement(bookID: otherBookID, seriesTitle: "Bleach", folderID: nil),
        ])
        XCTAssertEqual(split.removals, [onePiece])

        let naruto = ViewerSettingsScope.series("naruto").storageKey
        let taken = ViewerSettingsLayerLifecycle.plan(layers: [onePiece: [bookID], naruto: [otherBookID]], books: [
            Placement(bookID: bookID, seriesTitle: "Naruto", folderID: nil),
            Placement(bookID: otherBookID, seriesTitle: "Naruto", folderID: nil),
        ])
        XCTAssertEqual(taken.removals, [onePiece])
        XCTAssertTrue(taken.moves.isEmpty)
    }

    func testAFolderLayerStaysWithTheFolderAndCountsOnlyBooksWithoutASeries() {
        let folder = ViewerSettingsScope.folder(folderID).storageKey
        let books = [
            Placement(bookID: bookID, seriesTitle: nil, folderID: folderID),
            Placement(bookID: otherBookID, seriesTitle: "One Piece", folderID: folderID),
        ]
        let plan = ViewerSettingsLayerLifecycle.plan(layers: [folder: [bookID, otherBookID], onePiece: [otherBookID]], books: books)
        XCTAssertTrue(plan.removals.isEmpty)
        XCTAssertEqual(plan.members[folder], [bookID])
        XCTAssertNil(plan.members[onePiece])

        let moved = ViewerSettingsLayerLifecycle.plan(layers: [folder: [bookID]], books: [
            Placement(bookID: bookID, seriesTitle: nil, folderID: UUID()),
        ])
        XCTAssertEqual(moved.removals, [folder])
        XCTAssertTrue(moved.moves.isEmpty)
    }

    func testAPartlyRenamedSeriesKeepsItsLayerForTheBooksLeft() {
        let plan = ViewerSettingsLayerLifecycle.plan(layers: [onePiece: [bookID, otherBookID]], books: [
            Placement(bookID: bookID, seriesTitle: "One Piece", folderID: nil),
            Placement(bookID: otherBookID, seriesTitle: "Other", folderID: nil),
        ])
        XCTAssertFalse(plan.changesLayers)
        XCTAssertEqual(plan.members[onePiece], [bookID])
    }

    // MARK: Uncommitted changes across a reconcile

    func testAPendingSeriesEditFollowsTheSeriesRename() {
        let books = [Placement(bookID: bookID, seriesTitle: "One Piece (Color)", folderID: nil)]
        let plan = ViewerSettingsLayerLifecycle.plan(layers: [onePiece: [bookID]], books: books)
        let renamed = ViewerSettingsScope.series(LibraryOrganizer.normalizedSeriesTitle("One Piece (Color)")).storageKey
        let edit = override { $0.text.fontSize = 26 }

        let followed = ViewerSettingsLayerChanges.following(
            plan, liveKeys: ViewerSettingsLayerLifecycle.liveKeys(books), layers: [onePiece: edit], pending: [onePiece]
        )
        XCTAssertEqual(followed.pending, [renamed])
        XCTAssertEqual(followed.layers[renamed]?.applied(to: ViewerSettings()).text.fontSize, 26)
        XCTAssertNil(followed.layers[onePiece])
    }

    func testAPendingEditToTheRenamedSeriesWinsOverTheOneThatFollows() {
        let books = [Placement(bookID: bookID, seriesTitle: "Naruto", folderID: nil)]
        let naruto = ViewerSettingsScope.series("naruto").storageKey
        let plan = ViewerSettingsLayerLifecycle.plan(layers: [onePiece: [bookID]], books: books)
        let followed = ViewerSettingsLayerChanges.following(
            plan, liveKeys: ViewerSettingsLayerLifecycle.liveKeys(books),
            layers: [onePiece: override { $0.text.fontSize = 26 }, naruto: override { $0.text.fontSize = 30 }],
            pending: [onePiece, naruto]
        )
        XCTAssertEqual(followed.pending, [naruto])
        XCTAssertEqual(followed.layers[naruto]?.applied(to: ViewerSettings()).text.fontSize, 30)
    }

    func testAPendingEditToAScopeNoBookUsesIsDropped() {
        let books = [Placement(bookID: bookID, seriesTitle: nil, folderID: nil)]
        let folder = ViewerSettingsScope.folder(folderID).storageKey
        let bookKey = ViewerSettingsScope.book(bookID).storageKey
        let followed = ViewerSettingsLayerChanges.following(
            .init(), liveKeys: ViewerSettingsLayerLifecycle.liveKeys(books),
            layers: [folder: override { $0.text.fontSize = 26 }, bookKey: override { $0.text.fontSize = 22 }],
            pending: [folder, bookKey]
        )
        XCTAssertEqual(followed.pending, [bookKey])
        XCTAssertNil(followed.layers[folder])
    }

    // MARK: Restore

    func testARestoreOnlyBringsGroupLayersItsPermittedBooksUse() {
        let vaultOnly = ViewerSettingsScope.series("diary").storageKey
        let folder = ViewerSettingsScope.folder(folderID).storageKey
        let groups = [onePiece: override { $0.text.fontSize = 21 }, vaultOnly: override { $0.theme = .dark },
                      folder: override { $0.text.fontSize = 19 }]
        let permitted = [Placement(bookID: bookID, seriesTitle: "One Piece", folderID: folderID)]
        XCTAssertEqual(Set(ViewerSettingsLayerLifecycle.restorableGroups(groups, usedBy: permitted).keys), [onePiece])
        XCTAssertTrue(ViewerSettingsLayerLifecycle.restorableGroups(groups, usedBy: []).isEmpty)
    }

    // MARK: Backups

    func testBackupsCarrySeriesAndFolderLayersAndOlderBackupsHaveNone() throws {
        var snapshot = LibraryBackupSnapshot(books: [], viewerSettings: ViewerSettings())
        let layer = override { $0.text.fontSize = 21 }
        snapshot.groupViewerSettings = [onePiece: layer]
        let decoded = try LibraryBackupSnapshot.decode(fromJSON: snapshot.encodedJSON())
        XCTAssertEqual(decoded.groupViewerSettings, [onePiece: layer])

        var older = try XCTUnwrap(JSONSerialization.jsonObject(with: snapshot.encodedJSON()) as? [String: Any])
        older["groupViewerSettings"] = nil
        let olderData = try JSONSerialization.data(withJSONObject: older)
        XCTAssertEqual(try LibraryBackupSnapshot.decode(fromJSON: olderData).groupViewerSettings, [:])
    }
}
