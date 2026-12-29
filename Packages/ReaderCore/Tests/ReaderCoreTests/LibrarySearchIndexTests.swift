import Foundation
import XCTest
@testable import ReaderCore

final class LibrarySearchIndexTests: XCTestCase {
    private func book(_ title: String, _ author: String? = nil, _ series: String? = nil, secret: Bool = false) -> Book {
        Book(title: title, format: .plainText, relativePath: "a.txt", fileSizeBytes: 100,
             seriesTitle: series, author: author, isSecretVault: secret)
    }

    private func compare(
        _ books: [Book], terms: [String], budgets: [Int] = [0, 1, 7, 47, 4 * 1024 * 1024],
        file: StaticString = #filePath, line: UInt = #line
    ) {
        for scope in [LibraryOrganizer.Scope.library, .vaultUnlocked] {
            let expected = terms.map { LibraryOrganizer.books(books, search: $0, scope: scope).map(\.id) }
            for budget in budgets {
                let index = LibrarySearchIndex(books.lazy, scope: scope, byteBudget: budget)
                for (term, ids) in zip(terms, expected) {
                    let positions = index.positions(matching: term)
                    XCTAssertEqual(positions.map { books[$0].id }, ids,
                                   "\(scope), \(budget) bytes, \(term.debugDescription)", file: file, line: line)
                }
            }
        }
    }

    func testOriginalOffsetsAndNoCrossFieldMatches() {
        let books = [
            book("vault", secret: true), book("a", "b", "c"), book("private a", secret: true),
            book("b", "a"), book("abc"), book("a\u{0}b"), book("c", nil, "ABC"), book("", nil, nil)
        ]
        let index = LibrarySearchIndex(books)
        XCTAssertEqual(index.positions(matching: "abc"), [4, 6])
        XCTAssertEqual(index.positions(matching: "A\u{0}b"), [5])
        XCTAssertEqual(index.positions(matching: " \n"), [1, 3, 4, 5, 6, 7])
        XCTAssertEqual(LibrarySearchIndex(books, scope: .vaultUnlocked).positions(matching: "a"), [0, 2])
        compare(books, terms: ["", "\n", "a", "ab", "BC", "\u{0}", "a\u{0}b", "abc", "private"])
    }

    func testUnicodeAndOversizeMetadataKeepOrganizerSemantics() {
        let books = [
            book("바다에서", "홍길동", "소설 2"), book("바다에서", "ＪＯＳÉ"),
            book("カフェ", "김민지", "문학"), book("초록", "Hélène", "夏 · 安"), book("한\u{11A8}"),
            book("옥상", "Ｅｌ　Niño", "호수의 별"), book("한글", "straße", "Καφές"),
            book("Iİı", "\u{0301}e", "ßĲ"), book("잠김", "École", "ＳＥＲＩＥＳ", secret: true),
            book(String(repeating: "Aa", count: 5000) + "B", "마지막", "🍎의 책")
        ]
        compare(books, terms: ["", "  ", "바다", "바다에서".decomposedStringWithCanonicalMapping,
                               "홍", "Jose", "MIN", "한", "한\u{11A8}", "ｶﾌｪ", "Cafe", "helene", "夏", "nino",
                               "El NiÑo", "straße", "STRASSE", "Καφές", "책", "ＳＥＲＩＥＳ", "i", "\u{0301}",
                               "저자 없음", String(repeating: "a", count: 37) + "b"])
    }

    func testRepeatedEditsAgainstMixedCatalog() {
        let parts = ["", "a", "B", "3", "나", "가", "힣", "염", "\u{11A8}", "Ř", "æ", "　", "\u{0}", "春", "Л",
                     "ß", "😀", "Ï", "İ", "Z", "\u{301}", "Ｆ", "\u{200D}", "；", "ⓐ", "\n", "\t"]
        var seed: UInt64 = 790
        func word(_ limit: Int) -> String {
            var value = ""
            for _ in 0..<limit {
                seed = seed &* 6_364_136_223_846_793_005 &+ 1
                value += parts[Int(seed >> 33) % parts.count]
            }
            return value
        }
        let books = (0..<95).map { i in book(word(6), word(4), word(4), secret: i.isMultiple(of: 7)) }
        let edits = parts + (0..<52).map { word(1 + $0 % 4) }
        compare(books, terms: edits, budgets: [13, 1300, 100_000])
    }
}
