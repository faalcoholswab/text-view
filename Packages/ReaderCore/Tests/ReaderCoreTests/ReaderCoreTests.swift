import Foundation
import ReaderCore
import XCTest

final class ReaderCoreTests: XCTestCase {
    func testFormatDetectionAllowsLeadingDotAndMixedCase() {
        XCTAssertEqual(BookFormat(fileExtension: ".TxT"), .plainText)
        XCTAssertEqual(BookFormat(fileExtension: ".SmI"), .plainText)
        XCTAssertEqual(BookFormat(fileExtension: "PDF"), .pdf)
        XCTAssertEqual(BookFormat(fileExtension: "ePuB"), .epub)
        XCTAssertEqual(BookFormat(fileExtension: ".CbZ"), .comicArchive)
        XCTAssertEqual(BookFormat(fileExtension: "CBR"), .comicArchive)
        XCTAssertEqual(BookFormat(fileExtension: ".ZIP"), .comicArchive)
        XCTAssertNil(BookFormat(fileExtension: "volume.txt"))
        XCTAssertEqual(BookFormat(fileExtension: "rar"), .comicArchive)
        XCTAssertNil(BookFormat(fileExtension: "tar"))
        XCTAssertNil(BookFormat(fileExtension: ""))
        XCTAssertEqual(BookFormat.allCases.filter(\.isPageBased), [.pdf, .comicArchive])
    }

    func testStageThreeFormatsKeepEarlierRawValuesAndMapMarkdownToText() throws {
        XCTAssertEqual(BookFormat(fileExtension: ".MD"), .markdown)
        XCTAssertEqual(BookFormat(fileExtension: "markdown"), .markdown)
        XCTAssertEqual(BookFormat(fileExtension: "HTML"), .html)
        XCTAssertEqual(BookFormat(fileExtension: ".htm"), .html)
        XCTAssertEqual(BookFormat(fileExtension: "AZW3"), .mobi)
        XCTAssertEqual(BookFormat(fileExtension: "fb2"), .fb2)
        XCTAssertEqual(BookFormat(fileExtension: "docx"), .docx)
        XCTAssertEqual(BookFormat(rawValue: "plainText"), .plainText)
        XCTAssertEqual(BookFormat.allCases.filter(\.usesChapterLocation), [.epub, .html, .markdown, .fb2, .docx, .mobi])
        XCTAssertFalse(BookFormat.html.isPageBased)
        let raw = try JSONDecoder().decode([BookFormat].self, from: Data(#"["plainText","pdf","epub","comicArchive"]"#.utf8))
        XCTAssertEqual(raw, [.plainText, .pdf, .epub, .comicArchive])
    }

    func testPhaseThreeDocumentFormatsOpenAsChaptersAndRoundTrip() throws {
        for (suffix, format) in [("mobi", BookFormat.mobi), ("AZW", .mobi), (".prc", .mobi), ("pdb", .mobi), ("FB2", .fb2),
                                 ("Docx", .docx), ("md", .markdown)] {
            XCTAssertEqual(BookFormat(fileExtension: suffix), format, suffix)
        }
        let extensions = BookFormat.allCases.flatMap(\.fileExtensions)
        XCTAssertEqual(extensions.count, Set(extensions).count, "every extension names one format")
        for format in [BookFormat.markdown, .fb2, .docx, .mobi] {
            XCTAssertTrue(format.usesChapterLocation)
            XCTAssertFalse(format.isPageBased)
            XCTAssertFalse(format.displayName.isEmpty)
            let book = Book(title: "t", format: format, relativePath: "Library/x.\(format.fileExtensions[0])", fileSizeBytes: 1)
            XCTAssertEqual(try JSONDecoder().decode(Book.self, from: JSONEncoder().encode(book)).format, format)
        }
        let legacy = Book(title: "notes", format: .plainText, relativePath: "Library/x.md", fileSizeBytes: 1)
        XCTAssertEqual(try JSONDecoder().decode(Book.self, from: JSONEncoder().encode(legacy)).format, .plainText)
    }

    func testEPUBLocationPacksChapterAndProgressExactly() {
        let location = EPUBLocation(chapterIndex: 7, chapterProgress: 0.29)
        XCTAssertEqual(location.packed, 7_290_000)
        XCTAssertEqual(EPUBLocation(packed: location.packed), location)
        XCTAssertEqual(EPUBLocation(packed: EPUBLocation(packed: 3_123_457).packed).packed, 3_123_457)
        XCTAssertEqual(EPUBLocation(chapterIndex: 2, chapterProgress: 1).packed, 2_999_999)
        XCTAssertEqual(EPUBLocation(chapterIndex: -4, chapterProgress: .nan), EPUBLocation(chapterIndex: 0, chapterProgress: 0))
        XCTAssertEqual(EPUBLocation(packed: .max).chapterIndex, EPUBLocation.maxChapterIndex)
        XCTAssertEqual(location.clamped(chapterCount: 3), EPUBLocation(chapterIndex: 2, chapterProgress: 1))
        XCTAssertEqual(location.clamped(chapterCount: 0), EPUBLocation(chapterIndex: 0, chapterProgress: 0))
        XCTAssertEqual(EPUBLocation(chapterIndex: 1, chapterProgress: 0.5).bookFraction(chapterCount: 4), 0.375)
    }

    func testChapterProgressIgnoresFileSizeAndBookmarkCarriesLocation() throws {
        let bookID = UUID()
        let progress = ReadingProgress(
            bookID: bookID, location: EPUBLocation(chapterIndex: 3, chapterProgress: 0.5), chapterCount: 4
        )
        XCTAssertEqual(progress.epubLocation, EPUBLocation(chapterIndex: 3, chapterProgress: 0.5))
        XCTAssertEqual(progress.fraction, 0.875)
        let stored = progress.validated(format: .epub, fileSize: 1_024)
        XCTAssertEqual(stored, progress)
        XCTAssertEqual(progress.validated(format: .html, fileSize: 1).epubLocation, progress.epubLocation)
        try assertRoundTrip(progress)
        let bookmark = Bookmark(bookID: bookID, location: progress.epubLocation, previewText: " 3장 ")
        XCTAssertEqual(bookmark.epubLocation, progress.epubLocation)
        XCTAssertEqual(bookmark.previewText, "3장")
        try assertRoundTrip(bookmark)
    }

    func testEPUBRenderModeDefaultsAndDecodesLeniently() throws {
        let decoder = JSONDecoder()
        XCTAssertEqual(try decoder.decode(ViewerSettings.self, from: Data("{}".utf8)).epubRenderMode, .richWithImages)
        XCTAssertEqual(
            try decoder.decode(ViewerSettings.self, from: Data(#"{"epubRenderMode":"textOnly"}"#.utf8)).epubRenderMode,
            .textOnly
        )
        for unknown in [#"{"epubRenderMode":"future"}"#, #"{"epubRenderMode":3}"#] {
            XCTAssertEqual(try decoder.decode(ViewerSettings.self, from: Data(unknown.utf8)).epubRenderMode, .richWithImages)
        }
        for mode in EPUBRenderMode.allCases { try assertRoundTrip(ViewerSettings(epubRenderMode: mode)) }
    }

    func testPageProgressStoresClampedIndexAndCountsLastPageAsRead() throws {
        let bookID = UUID()
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let middle = ReadingProgress(bookID: bookID, pageIndex: 4, pageCount: 10, updatedAt: date)
        XCTAssertEqual(middle.pageIndex, 4)
        XCTAssertEqual(middle.byteOffset, 4)
        XCTAssertEqual(middle.fraction, 0.5)
        XCTAssertEqual(ReadingProgress(bookID: bookID, pageIndex: 99, pageCount: 10).pageIndex, 9)
        XCTAssertEqual(ReadingProgress(bookID: bookID, pageIndex: 99, pageCount: 10).fraction, 1)
        XCTAssertEqual(ReadingProgress(bookID: bookID, pageIndex: -3, pageCount: 10).pageIndex, 0)
        let empty = ReadingProgress(bookID: bookID, pageIndex: 5, pageCount: 0)
        XCTAssertEqual(empty.pageIndex, 0)
        XCTAssertEqual(empty.fraction, 0)
        try assertRoundTrip(middle)
    }

    func testFormatAwareValidationKeepsPageFractionButRecomputesTextFraction() {
        let page = ReadingProgress(bookID: UUID(), pageIndex: 4, pageCount: 10)
        let comic = page.validated(format: .comicArchive, fileSize: 1_000)
        XCTAssertEqual(comic.pageIndex, 4)
        XCTAssertEqual(comic.fraction, 0.5)
        XCTAssertEqual(comic.updatedAt, page.updatedAt)
        XCTAssertEqual(page.validated(format: .pdf, fileSize: 2).pageIndex, 2)
        let text = page.validated(format: .plainText, fileSize: 1_000)
        XCTAssertEqual(text, page.validated(fileSize: 1_000))
        XCTAssertEqual(text.fraction, 0.004)
    }

    func testNearEndPositionOnlyFinishesAtTheFormatsOwnEnd() {
        let id = UUID()
        let near = ReadingProgress(bookID: id, byteOffset: 98, fraction: 0.99)
        let end = ReadingProgress(bookID: id, byteOffset: 99, fraction: 1)
        for format in [BookFormat.pdf, .comicArchive] {
            XCTAssertFalse(near.isFinished(format: format, fileSize: 1_000))
            XCTAssertTrue(end.isFinished(format: format, fileSize: 1_000))
        }
        XCTAssertFalse(end.isFinished(format: .plainText, fileSize: 100))
        XCTAssertTrue(end.isFinished(format: .plainText, fileSize: 99))
        let empty = ReadingProgress(bookID: id, byteOffset: 0, fraction: 1)
        XCTAssertFalse(empty.isFinished(format: .plainText, fileSize: 0))

        let beforeLast = ReadingProgress(bookID: id, location: .init(chapterIndex: 198, chapterProgress: 1), chapterCount: 200)
        let notAtBottom = ReadingProgress(bookID: id, location: .init(chapterIndex: 199, chapterProgress: 0.99), chapterCount: 200)
        let bottom = ReadingProgress(bookID: id, location: .init(chapterIndex: 199, chapterProgress: 0.995), chapterCount: 200)
        for format in [BookFormat.epub, .html, .markdown, .fb2, .docx, .mobi] {
            XCTAssertFalse(beforeLast.isFinished(format: format, fileSize: 1))
            XCTAssertFalse(notAtBottom.isFinished(format: format, fileSize: 1))
            XCTAssertTrue(bottom.isFinished(format: format, fileSize: 1))
        }
    }

    func testPageBookmarkStoresIndexInByteOffset() throws {
        let bookmark = Bookmark(bookID: UUID(), pageIndex: 12, previewText: " 13쪽 ")
        XCTAssertEqual(bookmark.pageIndex, 12)
        XCTAssertEqual(bookmark.byteOffset, 12)
        XCTAssertEqual(bookmark.previewText, "13쪽")
        XCTAssertEqual(Bookmark(bookID: UUID(), pageIndex: -1, previewText: "").pageIndex, 0)
        try assertRoundTrip(bookmark)
    }

    func testReadingModelsRoundTrip() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let book = Book(
            title: "첫 번째 책", format: .plainText, relativePath: "Library/book.txt", fileSizeBytes: 168,
            preferredEncodingID: "cp949", addedAt: date, lastOpenedAt: date
        )
        let progress = ReadingProgress(bookID: book.id, byteOffset: 42, fraction: 0.25, updatedAt: date)
        let bookmark = Bookmark(bookID: book.id, byteOffset: 42, previewText: "다시 읽기", createdAt: date)

        try assertRoundTrip(book)
        try assertRoundTrip(progress)
        try assertRoundTrip(bookmark)
    }

    func testProgressClampsNonFiniteAndOutOfRangeFractions() {
        let bookID = UUID()
        XCTAssertEqual(ReadingProgress(bookID: bookID, byteOffset: 0, fraction: -0.25).fraction, 0)
        XCTAssertEqual(ReadingProgress(bookID: bookID, byteOffset: 0, fraction: .infinity).fraction, 1)
        XCTAssertEqual(ReadingProgress(bookID: bookID, byteOffset: 0, fraction: .nan).fraction, 0)
    }

    func testRestoredProgressClampsOffsetAndRecomputesFraction() {
        let original = ReadingProgress(bookID: UUID(), byteOffset: 42, fraction: 0.9)
        let within = original.validated(fileSize: 168)
        XCTAssertEqual(within.byteOffset, 42)
        XCTAssertEqual(within.fraction, 0.25)
        XCTAssertEqual(within.updatedAt, original.updatedAt)
        let clipped = original.validated(fileSize: 32)
        XCTAssertEqual(clipped.byteOffset, 32)
        XCTAssertEqual(clipped.fraction, 1)
        let empty = original.validated(fileSize: 0)
        XCTAssertEqual(empty.byteOffset, 0)
        XCTAssertEqual(empty.fraction, 0)
    }

    func testBookmarkTrimsAndTruncatesByCharacter() {
        let expected = String(repeating: "👩🏽‍💻", count: 120)
        let bookmark = Bookmark(bookID: UUID(), byteOffset: 42, previewText: "\n \(expected)끝 \t")
        XCTAssertEqual(bookmark.previewText, expected)
        XCTAssertEqual(Bookmark(bookID: bookmark.bookID, byteOffset: 42, previewText: "\t\n ").previewText, "")
    }

    func testDecodedBookmarkNormalizesWhitespaceAndCharacterCount() throws {
        let expected = String(repeating: "👩🏽‍💻", count: 120)
        let original = Bookmark(bookID: UUID(), byteOffset: 42, previewText: "sample")
        var json = try jsonObject(original)
        json["previewText"] = "\n \(expected)끝 \t"
        let data = try JSONSerialization.data(withJSONObject: json)
        let decoded = try JSONDecoder().decode(Bookmark.self, from: data)
        XCTAssertEqual(decoded.previewText, expected)
        XCTAssertEqual(decoded.id, original.id)
        XCTAssertEqual(decoded.byteOffset, 42)
    }

    func testProgressClampsWhenDecodingPersistedValue() throws {
        let progress = ReadingProgress(bookID: UUID(), byteOffset: 2, fraction: 0.5)
        var json = try jsonObject(progress)
        json["fraction"] = 1.5
        let data = try JSONSerialization.data(withJSONObject: json)

        let decoded = try JSONDecoder().decode(ReadingProgress.self, from: data)
        XCTAssertEqual(decoded.fraction, 1)
        XCTAssertEqual(decoded.byteOffset, 2)
    }

    func testRemoteServerRoundTripsWithCredentialReference() throws {
        let endpoint = try XCTUnwrap(URL(string: "https://example.test/catalog"))
        let server = try RemoteServer(name: "카탈로그", kind: .opds, endpoint: endpoint, credentialID: UUID())
        try assertRoundTrip(server)
    }

    func testLegacyRemoteServerWithoutConsentGrandfathersOnlyHTTP() throws {
        let id = "fe76a85a-6ef4-433e-b16a-441a620ee98c"
        let cases: [(scheme: String, kind: String, allowed: Bool)] = [
            ("HTTP", "webDAV", true), ("https", "webDAV", false), ("smb", "smb", false),
        ]
        for (scheme, kind, allowed) in cases {
            let legacy = Data("""
                {"id":"\(id)","name":"Library","kind":"\(kind)","endpoint":"\(scheme)://example.test/library"}
                """.utf8)
            let server = try JSONDecoder().decode(RemoteServer.self, from: legacy)
            XCTAssertEqual(server.allowsUnencryptedCredentials, allowed, scheme)
            try assertRoundTrip(server)
        }
    }

    func testNewHTTPServerDefaultsToNoConsentAndKeepsItWhenDecoded() throws {
        let endpoint = try XCTUnwrap(URL(string: "http://example.test/catalog"))
        let server = try RemoteServer(name: "카탈로그", kind: .opds, endpoint: endpoint, credentialID: UUID())
        XCTAssertFalse(server.allowsUnencryptedCredentials)
        try assertRoundTrip(server)
    }

    func testAcceptsAllowedEndpointSchemesForEachKind() throws {
        let cases: [(RemoteServer.Kind, String)] = [
            (.webDAV, "https://example.test/library"),
            (.webDAV, "http://example.test/library"),
            (.opds, "http://example.test/catalog"),
            (.smb, "smb://example.test/share"),
        ]
        for (kind, address) in cases {
            let endpoint = try XCTUnwrap(URL(string: address))
            let server = try RemoteServer(name: "서재", kind: kind, endpoint: endpoint)
            XCTAssertEqual(server.endpoint, endpoint)
        }
    }

    func testRemoteServerRejectsUnsafeEndpointsOnInitAndDecode() throws {
        let cases: [(RemoteServer.Kind, String, RemoteServer.ConfigurationError)] = [
            (.webDAV, "catalog", .endpointMustBeAbsoluteWithHost),
            (.webDAV, "https:/catalog", .endpointMustBeAbsoluteWithHost),
            (.webDAV, "ftp://example.test/catalog", .endpointSchemeNotAllowed),
            (.opds, "smb://example.test/catalog", .endpointSchemeNotAllowed),
            (.smb, "https://example.test/catalog", .endpointSchemeNotAllowed),
            (.webDAV, "https://reader@example.test/catalog", .endpointContainsUserInfo),
            (.webDAV, "https://example.test/catalog?mode=list", .endpointContainsQueryOrFragment),
            (.opds, "https://example.test/catalog?", .endpointContainsQueryOrFragment),
            (.opds, "https://example.test/catalog#", .endpointContainsQueryOrFragment),
            (.webDAV, "https://%FF@example.test/catalog", .endpointContainsUserInfo),
            (.webDAV, "https://reader:%FF@example.test/catalog", .endpointContainsUserInfo),
            (.opds, "https://example.test/catalog?%FF", .endpointContainsQueryOrFragment),
            (.opds, "https://example.test/catalog#%FF", .endpointContainsQueryOrFragment),
        ]
        let valid = try XCTUnwrap(URL(string: "https://example.test/catalog"))
        let server = try RemoteServer(name: "서재", kind: .webDAV, endpoint: valid)
        for (kind, address, expected) in cases {
            let endpoint = try XCTUnwrap(URL(string: address))
            XCTAssertThrowsError(try RemoteServer(name: "서재", kind: kind, endpoint: endpoint), address) { error in
                XCTAssertEqual(error as? RemoteServer.ConfigurationError, expected)
            }
            var json = try jsonObject(server)
            json["kind"] = kind.rawValue
            json["endpoint"] = try jsonObject(["endpoint": endpoint])["endpoint"]
            let data = try JSONSerialization.data(withJSONObject: json)
            XCTAssertThrowsError(try JSONDecoder().decode(RemoteServer.self, from: data), address) { error in
                XCTAssertEqual(error as? RemoteServer.ConfigurationError, expected)
            }
        }
    }

    func testViewerSettingsDefaultsAndRoundTrip() throws {
        var settings = ViewerSettings()
        XCTAssertEqual(settings.text.fontSize, 18)
        XCTAssertGreaterThan(settings.text.lineHeightMultiple, 1)
        XCTAssertEqual(settings.comic.readingDirection, .leftToRight)
        XCTAssertEqual(settings.comic.fitMode, .fitScreen)
        XCTAssertEqual(settings.theme, .light)
        XCTAssertEqual(settings.readingMode, .paged)
        XCTAssertEqual(settings.text.horizontalMargin, 20)
        XCTAssertEqual(settings.text.fontStyle, .system)
        settings.comic.readingDirection = .rightToLeft
        settings.text.fontSize = 21
        settings.text.horizontalMargin = 36
        settings.text.fontStyle = .serif
        settings.theme = .sepia
        settings.readingMode = .scroll
        try assertRoundTrip(settings)
    }

    func testReaderLayoutAndBehaviorDefaultsValidationAndRoundTrip() throws {
        let settings = ViewerSettings()
        XCTAssertEqual(settings.text.paragraphSpacing, 8)
        XCTAssertEqual(settings.text.verticalMargin, 10)
        XCTAssertEqual(settings.text.alignment, .leading)
        XCTAssertEqual(
            settings.reader,
            .init(autoHideChrome: true, showStatusFooter: true, pageTransition: .instant,
                  reverseTapZones: false, keepScreenAwake: false)
        )
        XCTAssertTrue(settings.reader.showQuickNavigationButtons)
        XCTAssertEqual(settings.reader.autoPageTurnInterval, 0)
        XCTAssertTrue(settings.reader.speechSkipSymbols)
        XCTAssertFalse(settings.text.unwrapHardLineBreaks)

        var text = ViewerSettings.Text(paragraphSpacing: .nan, verticalMargin: .infinity)
        XCTAssertEqual(text.paragraphSpacing, 8)
        XCTAssertEqual(text.verticalMargin, 10)
        text = ViewerSettings.Text(paragraphSpacing: 99, verticalMargin: -5)
        XCTAssertEqual(text.paragraphSpacing, 32)
        XCTAssertEqual(text.verticalMargin, 0)
        text.paragraphSpacing = -1
        text.verticalMargin = 200
        XCTAssertEqual(text.paragraphSpacing, 0)
        XCTAssertEqual(text.verticalMargin, 64)
        text.paragraphSpacing = -.infinity
        text.verticalMargin = .nan
        XCTAssertEqual(text.paragraphSpacing, 8)
        XCTAssertEqual(text.verticalMargin, 10)

        let custom = ViewerSettings(
            theme: .amoled, readingMode: .scroll,
            text: .init(paragraphSpacing: 12, verticalMargin: 30, alignment: .justified),
            reader: .init(autoHideChrome: false, showStatusFooter: false, pageTransition: .instant,
                          reverseTapZones: true, keepScreenAwake: true)
        )
        try assertRoundTrip(custom)
        let json = try jsonObject(custom)
        XCTAssertEqual(json["theme"] as? String, "amoled")
        XCTAssertEqual((json["reader"] as? [String: Any])?["pageTransition"] as? String, "instant")
        XCTAssertEqual((json["text"] as? [String: Any])?["alignment"] as? String, "justified")
        for theme in ViewerSettings.Theme.allCases { try assertRoundTrip(ViewerSettings(theme: theme)) }
    }

    func testLegacySettingsWithoutNewKeysDecodeWithDefaults() throws {
        let decoder = JSONDecoder()
        let legacy = Data("""
            {"theme":"dark","readingMode":"scroll","epubRenderMode":"textOnly",
             "text":{"fontSize":22,"lineHeightMultiple":1.6,"horizontalMargin":24,"fontStyle":"serif"},
             "comic":{"readingDirection":"rightToLeft","fitMode":"fitWidth"}}
            """.utf8)
        let decoded = try decoder.decode(ViewerSettings.self, from: legacy)
        XCTAssertEqual(decoded.theme, .dark)
        XCTAssertEqual(decoded.epubRenderMode, .textOnly)
        XCTAssertEqual(decoded.text.fontSize, 22)
        XCTAssertEqual(decoded.text.fontStyle, .serif)
        XCTAssertEqual(decoded.text.paragraphSpacing, 8)
        XCTAssertEqual(decoded.text.verticalMargin, 10)
        XCTAssertEqual(decoded.text.alignment, .leading)
        XCTAssertEqual(decoded.comic.readingDirection, .rightToLeft)
        XCTAssertEqual(decoded.reader, ViewerSettings.ReaderBehavior())
        XCTAssertEqual(decoded.readingMode, .paged)
        let current = Data(#"{"readingMode":"scroll","reader":{}}"#.utf8)
        XCTAssertEqual(try decoder.decode(ViewerSettings.self, from: current).readingMode, .scroll)
        XCTAssertEqual(try decoder.decode(ViewerSettings.self, from: current).reader, ViewerSettings.ReaderBehavior())

        let wrong = Data("""
            {"theme":"amoled","reader":{"autoHideChrome":"yes","showStatusFooter":false,
             "pageTransition":"future","reverseTapZones":"true","keepScreenAwake":true},
             "text":{"paragraphSpacing":"wide","verticalMargin":1e9,"alignment":"center"}}
            """.utf8)
        let lenient = try decoder.decode(ViewerSettings.self, from: wrong)
        XCTAssertEqual(lenient.theme, .amoled)
        XCTAssertEqual(
            lenient.reader,
            .init(autoHideChrome: true, showStatusFooter: false, pageTransition: .instant,
                  reverseTapZones: false, keepScreenAwake: true)
        )
        XCTAssertEqual(lenient.text.paragraphSpacing, 8)
        XCTAssertEqual(lenient.text.verticalMargin, 64)
        XCTAssertEqual(lenient.text.alignment, .leading)
        let quickOff = Data(#"{"reader":{"showQuickNavigationButtons":false}}"#.utf8)
        XCTAssertFalse(try decoder.decode(ViewerSettings.self, from: quickOff).reader.showQuickNavigationButtons)
        let quickWrong = Data(#"{"reader":{"showQuickNavigationButtons":"no"}}"#.utf8)
        XCTAssertTrue(try decoder.decode(ViewerSettings.self, from: quickWrong).reader.showQuickNavigationButtons)
        let badReader = Data(#"{"reader":[1,2]}"#.utf8)
        XCTAssertEqual(try decoder.decode(ViewerSettings.self, from: badReader).reader, ViewerSettings.ReaderBehavior())
    }

    func testTypographyDefaultsClampingAndLegacyDecode() throws {
        let defaults = ViewerSettings.Text()
        XCTAssertEqual(defaults.letterSpacing, 0)
        XCTAssertEqual(defaults.firstLineIndent, 0)
        XCTAssertEqual(defaults.fontWeight, .regular)

        var text = ViewerSettings.Text(letterSpacing: 1, firstLineIndent: -2)
        XCTAssertEqual(text.letterSpacing, 0.2)
        XCTAssertEqual(text.firstLineIndent, 0)
        text.letterSpacing = -1
        text.firstLineIndent = 10
        XCTAssertEqual(text.letterSpacing, -0.05)
        XCTAssertEqual(text.firstLineIndent, 4)
        text.letterSpacing = .nan
        text.firstLineIndent = .infinity
        XCTAssertEqual(text.letterSpacing, 0)
        XCTAssertEqual(text.firstLineIndent, 0)

        try assertRoundTrip(ViewerSettings(text: .init(letterSpacing: 0.05, firstLineIndent: 1, fontWeight: .semibold)))

        let decoder = JSONDecoder()
        let legacy = Data(#"{"text":{"fontSize":20}}"#.utf8)
        let decoded = try decoder.decode(ViewerSettings.self, from: legacy)
        XCTAssertEqual(decoded.text.fontSize, 20)
        XCTAssertEqual(decoded.text.letterSpacing, 0)
        XCTAssertEqual(decoded.text.firstLineIndent, 0)
        XCTAssertEqual(decoded.text.fontWeight, .regular)

        let wrong = Data(#"{"text":{"letterSpacing":"wide","firstLineIndent":9,"fontWeight":"heavy"}}"#.utf8)
        let lenient = try decoder.decode(ViewerSettings.self, from: wrong)
        XCTAssertEqual(lenient.text.letterSpacing, 0)
        XCTAssertEqual(lenient.text.firstLineIndent, 4)
        XCTAssertEqual(lenient.text.fontWeight, .regular)
    }

    func testImageZoomTriggerDefaultsRoundTripsAndDecodesLeniently() throws {
        let decoder = JSONDecoder()
        XCTAssertEqual(ViewerSettings().reader.imageZoomTrigger, .longPress)
        XCTAssertEqual(ViewerSettings.ReaderBehavior.ImageZoomTrigger.allCases, [.longPress, .tap, .off])

        for trigger in ViewerSettings.ReaderBehavior.ImageZoomTrigger.allCases {
            let settings = ViewerSettings(reader: .init(imageZoomTrigger: trigger))
            try assertRoundTrip(settings)
            let reader = try XCTUnwrap(try jsonObject(settings)["reader"] as? [String: Any])
            XCTAssertEqual(reader["imageZoomTrigger"] as? String, trigger.rawValue)
        }

        let legacy = Data(#"{"reader":{"autoHideChrome":false,"reverseTapZones":true}}"#.utf8)
        let decoded = try decoder.decode(ViewerSettings.self, from: legacy).reader
        XCTAssertEqual(decoded.imageZoomTrigger, .longPress)
        XCTAssertFalse(decoded.autoHideChrome)
        XCTAssertTrue(decoded.reverseTapZones)
        XCTAssertEqual(try decoder.decode(ViewerSettings.self, from: Data("{}".utf8)).reader.imageZoomTrigger, .longPress)

        for invalid in [#""doubleTap""#, "3", "null", "[]"] {
            let json = Data(#"{"reader":{"imageZoomTrigger":\#(invalid),"keepScreenAwake":true}}"#.utf8)
            let reader = try decoder.decode(ViewerSettings.self, from: json).reader
            XCTAssertEqual(reader.imageZoomTrigger, .longPress, invalid)
            XCTAssertTrue(reader.keepScreenAwake, invalid)
        }
        let tap = Data(#"{"reader":{"imageZoomTrigger":"tap"}}"#.utf8)
        XCTAssertEqual(try decoder.decode(ViewerSettings.self, from: tap).reader.imageZoomTrigger, .tap)
    }

    func testImageGalleryExitBehaviorDefaultsRoundTripsAndDecodesLeniently() throws {
        let decoder = JSONDecoder()
        XCTAssertEqual(ViewerSettings().reader.imageGalleryExitBehavior, .stayAtOriginal)
        XCTAssertEqual(
            ViewerSettings.ReaderBehavior.ImageGalleryExitBehavior.allCases,
            [.stayAtOriginal, .moveToLastViewed]
        )

        for behavior in ViewerSettings.ReaderBehavior.ImageGalleryExitBehavior.allCases {
            let settings = ViewerSettings(reader: .init(imageGalleryExitBehavior: behavior))
            try assertRoundTrip(settings)
            let reader = try XCTUnwrap(try jsonObject(settings)["reader"] as? [String: Any])
            XCTAssertEqual(reader["imageGalleryExitBehavior"] as? String, behavior.rawValue)
        }

        let legacy = Data(#"{"reader":{"autoHideChrome":false}}"#.utf8)
        XCTAssertEqual(try decoder.decode(ViewerSettings.self, from: legacy).reader.imageGalleryExitBehavior, .stayAtOriginal)

        for invalid in [#""follow""#, "1", "null", "{}"] {
            let json = Data(#"{"reader":{"imageGalleryExitBehavior":\#(invalid),"keepScreenAwake":true}}"#.utf8)
            let reader = try decoder.decode(ViewerSettings.self, from: json).reader
            XCTAssertEqual(reader.imageGalleryExitBehavior, .stayAtOriginal, invalid)
            XCTAssertTrue(reader.keepScreenAwake, invalid)
        }

        let move = Data(#"{"reader":{"imageGalleryExitBehavior":"moveToLastViewed"}}"#.utf8)
        XCTAssertEqual(
            try decoder.decode(ViewerSettings.self, from: move).reader.imageGalleryExitBehavior,
            .moveToLastViewed
        )
    }

    func testTextSettingsValidateInitialValuesAndAssignments() {
        var text = ViewerSettings.Text(fontSize: .nan, lineHeightMultiple: -1, horizontalMargin: -10)
        XCTAssertEqual(text.fontSize, 18)
        XCTAssertEqual(text.lineHeightMultiple, 1)
        XCTAssertEqual(text.horizontalMargin, 0)

        text.fontSize = -5
        text.lineHeightMultiple = .infinity
        text.horizontalMargin = .nan
        XCTAssertEqual(text.fontSize, 8)
        XCTAssertEqual(text.lineHeightMultiple, 1.4)
        XCTAssertEqual(text.horizontalMargin, 20)

        text.fontSize = 100
        text.lineHeightMultiple = 10
        text.horizontalMargin = 100
        XCTAssertEqual(text.fontSize, 72)
        XCTAssertEqual(text.lineHeightMultiple, 3)
        XCTAssertEqual(text.horizontalMargin, 64)
    }

    func testTextSettingsNormalizeNonFiniteAndNegativePersistedValues() throws {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN"
        )
        let nonFinite = Data(#"{"fontSize":"NaN","lineHeightMultiple":"Infinity","horizontalMargin":"-Infinity"}"#.utf8)
        XCTAssertEqual(try decoder.decode(ViewerSettings.Text.self, from: nonFinite), .init())

        let negative = Data(#"{"fontSize":-3,"lineHeightMultiple":-1,"horizontalMargin":-1}"#.utf8)
        let decoded = try decoder.decode(ViewerSettings.Text.self, from: negative)
        XCTAssertEqual(decoded.fontSize, 8)
        XCTAssertEqual(decoded.lineHeightMultiple, 1)
        XCTAssertEqual(decoded.horizontalMargin, 0)
    }

    func testViewerSettingsDecodeMissingKeysAndUnknownEnumValues() throws {
        let decoder = JSONDecoder()
        XCTAssertEqual(try decoder.decode(ViewerSettings.self, from: Data("{}".utf8)), ViewerSettings())
        let future = Data("""
            {"theme":"future","readingMode":"future","text":{"fontSize":24,"fontStyle":"future"},
             "comic":{"readingDirection":"future","pageFit":"future"},"newSetting":true}
            """.utf8)
        var expected = ViewerSettings()
        expected.text.fontSize = 24
        XCTAssertEqual(try decoder.decode(ViewerSettings.self, from: future), expected)
        let unknownFit = Data(#"{"readingDirection":"vertical","fitMode":"future","pageFit":"fitWidth"}"#.utf8)
        XCTAssertEqual(
            try decoder.decode(ViewerSettings.Comic.self, from: unknownFit),
            .init(readingDirection: .vertical, fitMode: .fitWidth)
        )
    }

    func testComicSettingsReadStageOneKeysAndWriteOnlyCurrentKeys() throws {
        let decoder = JSONDecoder()
        let stageOne = Data(#"{"comic":{"readingDirection":"rightToLeft","pageFit":"fitPage"}}"#.utf8)
        XCTAssertEqual(
            try decoder.decode(ViewerSettings.self, from: stageOne).comic,
            .init(readingDirection: .rightToLeft, fitMode: .fitScreen)
        )
        let stageOneWidth = Data(#"{"readingDirection":"leftToRight","pageFit":"fitWidth"}"#.utf8)
        XCTAssertEqual(try decoder.decode(ViewerSettings.Comic.self, from: stageOneWidth).fitMode, .fitWidth)
        let wrongTypes = Data(#"{"theme":7,"comic":{"readingDirection":[1],"fitMode":3,"pageFit":"fitWidth"}}"#.utf8)
        XCTAssertEqual(
            try decoder.decode(ViewerSettings.self, from: wrongTypes),
            ViewerSettings(comic: .init(readingDirection: .leftToRight, fitMode: .fitWidth))
        )

        for direction in ComicReadingDirection.allCases {
            for fit in ComicFitMode.allCases {
                let comic = ViewerSettings.Comic(readingDirection: direction, fitMode: fit)
                try assertRoundTrip(comic)
                let json = try jsonObject(comic)
                XCTAssertEqual(Set(json.keys), [
                    "readingDirection", "fitMode", "spreadMode", "coverPageAlone", "widePageAlone",
                    "marginCropMode", "matchAdjacentCropScale", "imageCorrection",
                ])
            }
        }
    }

    func testLineBreakModeAndStatusSettingsDecodeLegacyJSON() throws {
        let decoder = JSONDecoder()
        let legacyOn = try decoder.decode(ViewerSettings.Text.self, from: Data(#"{"unwrapHardLineBreaks":true}"#.utf8))
        XCTAssertEqual(legacyOn.lineBreakMode, .automatic)
        XCTAssertTrue(legacyOn.unwrapHardLineBreaks)
        let legacyOff = try decoder.decode(ViewerSettings.Text.self, from: Data(#"{"unwrapHardLineBreaks":false}"#.utf8))
        XCTAssertEqual(legacyOff.lineBreakMode, .original)
        XCTAssertEqual(try decoder.decode(ViewerSettings.Text.self, from: Data("{}".utf8)).lineBreakMode, .original)
        let both = try decoder.decode(
            ViewerSettings.Text.self, from: Data(#"{"unwrapHardLineBreaks":true,"lineBreakMode":"removeBreaks"}"#.utf8)
        )
        XCTAssertEqual(both.lineBreakMode, .removeBreaks)
        let unknown = try decoder.decode(
            ViewerSettings.Text.self, from: Data(#"{"unwrapHardLineBreaks":true,"lineBreakMode":"future"}"#.utf8)
        )
        XCTAssertEqual(unknown.lineBreakMode, .automatic)

        for mode in ViewerSettings.Text.LineBreakMode.allCases {
            let text = ViewerSettings.Text(lineBreakMode: mode)
            try assertRoundTrip(text)
            let json = try jsonObject(text)
            XCTAssertEqual(json["lineBreakMode"] as? String, mode.rawValue)
            XCTAssertEqual(json["unwrapHardLineBreaks"] as? Bool, mode != .original)
        }
        var text = ViewerSettings.Text()
        text.unwrapHardLineBreaks = true
        XCTAssertEqual(text.lineBreakMode, .automatic)

        let oldReader = try decoder.decode(
            ViewerSettings.ReaderBehavior.self, from: Data(#"{"speechSkipSymbols":false}"#.utf8)
        )
        XCTAssertFalse(oldReader.speechSkipSymbols)
        XCTAssertEqual(oldReader.speechSkippedCharacters, ViewerSettings.ReaderBehavior.defaultSpeechSkippedCharacters)
        XCTAssertFalse(oldReader.showClock)
        XCTAssertFalse(oldReader.showBattery)

        var reader = ViewerSettings.ReaderBehavior(speechSkippedCharacters: "★ ★\n☆\u{200B}", showClock: true, showBattery: true)
        XCTAssertEqual(reader.speechSkippedCharacters, "★☆")
        reader.speechSkippedCharacters = String(repeating: "가나", count: 200)
        XCTAssertEqual(reader.speechSkippedCharacters, "가나")
        reader.speechSkippedCharacters = ""
        XCTAssertEqual(reader.speechSkippedCharacters, "")
        try assertRoundTrip(ViewerSettings(reader: reader))
        try assertRoundTrip(ViewerSettings(reader: .init(showClock: true)))
    }

    func testAutoDetectTextChaptersDefaultsOnAndDecodesLegacyJSON() throws {
        let decoder = JSONDecoder()
        XCTAssertTrue(ViewerSettings().text.autoDetectTextChapters)
        XCTAssertTrue(try decoder.decode(ViewerSettings.self, from: Data("{}".utf8)).text.autoDetectTextChapters)
        let legacy = try decoder.decode(
            ViewerSettings.Text.self, from: Data(#"{"fontSize":20,"unwrapHardLineBreaks":true}"#.utf8)
        )
        XCTAssertTrue(legacy.autoDetectTextChapters)
        XCTAssertEqual(legacy.lineBreakMode, .automatic)
        XCTAssertTrue(
            try decoder.decode(ViewerSettings.Text.self, from: Data(#"{"autoDetectTextChapters":"x"}"#.utf8))
                .autoDetectTextChapters
        )
        let off = try decoder.decode(ViewerSettings.Text.self, from: Data(#"{"autoDetectTextChapters":false}"#.utf8))
        XCTAssertFalse(off.autoDetectTextChapters)

        for enabled in [true, false] {
            let settings = ViewerSettings(text: .init(autoDetectTextChapters: enabled))
            try assertRoundTrip(settings)
            let json = try jsonObject(settings.text)
            XCTAssertEqual(json["autoDetectTextChapters"] as? Bool, enabled)
        }
    }

    private func assertRoundTrip<T: Codable & Equatable>(
        _ value: T, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let decoded = try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
        XCTAssertEqual(decoded, value, file: file, line: line)
    }

    private func jsonObject<T: Encodable>(_ value: T) throws -> [String: Any] {
        let data = try JSONEncoder().encode(value)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
