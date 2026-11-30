import Foundation
import ReaderCore
import XCTest

final class LibraryIntegrityPropertyTests: XCTestCase {
    func testRestoreIsOrderIndependentOneToOneAndNeverGuessesPositions() throws {
        try readerPropertyCases(seed: 0x1719_05aa, count: 300) { random, _ in
            typealias Candidate = BackupRestoreMatching.Candidate
            let digests: [String?] = [nil, "invalid", String(repeating: "a", count: 64), String(repeating: "B", count: 64)]
            func candidate(_ number: Int) -> Candidate {
                .init(id: readerPropertyID(number), title: "Title \(random.int(0...2))",
                      fileSizeBytes: UInt64(random.int(1...3)), format: random.int(0...1) == 0 ? .epub : .pdf,
                      isSecretVault: random.int(0...3) == 0, contentSHA256: digests[random.int(0...3)])
            }
            let locals = (1...random.int(2...8)).map(candidate)
            let entries = (0..<random.int(2...12)).map { _ in candidate(random.int(1...10)) }
            let matches = BackupRestoreMatching.match(entries: entries, locals: locals)
            try requireReaderProperty(matches == BackupRestoreMatching.match(
                entries: random.shuffled(entries), locals: random.shuffled(locals)
            ), "input ordering changed restore destination")
            let duplicated = Dictionary(grouping: entries, by: \.id).filter { $0.value.count > 1 }.keys
            try requireReaderProperty(duplicated.allSatisfy { matches[$0] == .unmatched }, "duplicate backup IDs applied")
            var used = Set<UUID>()
            for entry in entries {
                guard case let .matched(localID, verified)? = matches[entry.id] else { continue }
                let local = try XCTUnwrap(locals.first { $0.id == localID })
                let verifiedBytes = entry.contentSHA256?.count == 64 && entry.contentSHA256?.lowercased()
                    == local.contentSHA256?.lowercased() && entry.fileSizeBytes == local.fileSizeBytes
                try requireReaderProperty(used.insert(localID).inserted && !duplicated.contains(localID)
                                          && entry.isSecretVault == local.isSecretVault
                                          && entry.format == local.format && verified == verifiedBytes,
                                          "entry=\(entry), local=\(local), verified=\(verified)")
            }
            let hashes = BackupRestoreMatching.contentCheckCandidates(entries: entries, locals: locals)
            let expected = Set(locals.filter { local in
                entries.contains { $0.contentSHA256?.count == 64 && $0.fileSizeBytes == local.fileSizeBytes && $0.format == local.format }
            }.map(\.id))
            try requireReaderProperty(hashes == expected, "restore hashes ineligible files or misses candidates")
        }
    }

    func testImportDuplicateSurvivesOnlyEquivalentIdentityAndUnchangedLink() throws {
        let digest = String(repeating: "a", count: 64)
        let book = Book(id: readerPropertyID(1), title: "Book", format: .epub, relativePath: "Library/book.epub",
                        fileSizeBytes: 10, contentSHA256: digest)
        for mask in 0..<32 {
            var current = book
            current.contentSHA256 = mask & 1 == 0 ? digest.uppercased() : String(repeating: "b", count: 64)
            if mask & 2 != 0 { current.isSecretVault = true }
            if mask & 4 != 0 { current.relativePath = "Elsewhere/book.epub" }
            if mask & 8 != 0 { current.storageMode = .linked }
            if mask & 16 != 0 { current.fileSizeBytes += 1 }
            try requireReaderProperty(ImportDuplicateRevalidation.stillMatches(current: current, matched: book)
                                      == (mask == 0), "duplicate mutation mask \(mask)")
        }
        let bookmarks: [Data?] = [nil, Data([1]), Data([2])]
        for linked in [false, true] {
            for hashed in [nil, 1, 2] {
                for current in [nil, 1, 2] {
                    for previous in bookmarks {
                        for observed in bookmarks {
                            let safe = hashed != nil && hashed == current && (!linked || (previous != nil && previous == observed))
                            try requireReaderProperty(ImportDuplicateRevalidation.isSameFile(
                                hashed: hashed, current: current, linked: linked, hashedBookmark: previous, currentBookmark: observed
                            ) == safe, "wrong file accepted for duplicate: \(linked) \(String(describing: hashed)) \(String(describing: current))")
                        }
                    }
                }
            }
        }
    }

    func testArchivedFileReuseRequiresExactlyOneContentMatchOnEachSide() throws {
        try readerPropertyCases(seed: 0xc0a5_1b9d, count: 150) { random, _ in
            typealias Ref = BackupRestoreMatching.ContentRef
            let good = ["a", "b", "c"]
            let groups = good.map { String(repeating: $0, count: 64) } + ["invalid"]
            func references(start: Int, count: Int) -> [Ref] {
                (start..<(start + count)).map { index in
                    let digest = groups[random.int(0...3)]
                    return Ref(id: readerPropertyID(index), format: random.int(0...1) == 0 ? .epub : .pdf,
                               digest: random.int(0...1) == 0 ? digest : digest.uppercased())
                }
            }
            let entries = references(start: 1, count: random.int(0...9))
            let locals = references(start: 20, count: random.int(0...9))
            var expected: [UUID: UUID] = [:]
            for digest in groups.dropLast() {
                for format in [BookFormat.epub, .pdf] {
                    let a = entries.filter { $0.digest.lowercased() == digest && $0.format == format }
                    let b = locals.filter { $0.digest.lowercased() == digest && $0.format == format }
                    if a.count == 1, b.count == 1 { expected[a[0].id] = b[0].id }
                }
            }
            let actual = BackupRestoreMatching.uniqueContentMatches(entries: random.shuffled(entries),
                                                                     locals: random.shuffled(locals))
            try requireReaderProperty(actual == expected, "reused an ambiguous or mismatched archived file")
        }
    }

    func testDeletionReplayOnlyRemovesOwnedUnreferencedOriginals() throws {
        let id = readerPropertyID(1)
        let a = "Library/\(id.uuidString).epub", b = "Library/.secret/\(id.uuidString).epub"
        let outside = "Library/../\(id.uuidString).epub"
        let fingerprint = LibraryDeletionJournal.FileFingerprint(size: 1, inode: 2, device: 3, modifiedNanoseconds: 4)
        let other = LibraryDeletionJournal.FileFingerprint(size: 1, inode: 2, device: 3, modifiedNanoseconds: 5)
        for linked in [false, true] {
            for path in [a, b, outside, "Library/other.epub"] {
                for recorded in [false, true] {
                    let book = Book(id: id, title: "Book", format: .epub, relativePath: path,
                                    fileSizeBytes: 1, storageMode: linked ? .linked : .copied)
                    let entry = LibraryDeletionJournal.Entry(book, files: recorded ? [
                        .init(path: path, fingerprint: fingerprint), .init(path: outside, fingerprint: fingerprint),
                    ] : nil)
                    let stored = try readerPropertyReload(entry)
                    let candidates = LibraryDeletionJournal.candidateFiles(for: stored)
                    let managed = !linked && (path == a || path == b)
                    let label = "\(linked) \(path) recorded=\(recorded)"
                    try requireReaderProperty(Set(candidates.map(\.path)) == (managed ? recorded ? [path] : [a, b] : []), label)
                    for file in candidates {
                        for current in [nil, fingerprint, other] {
                            for referenced in [false, true] {
                                let remove = !referenced && current != nil && (!recorded || current == fingerprint)
                                try requireReaderProperty(LibraryDeletionJournal.action(for: file, referenced: referenced, current: current)
                                                          == (remove ? .remove : .release), label)
                            }
                        }
                    }
                    try requireReaderProperty(!LibraryDeletionJournal.removesIDKeyedFiles(for: stored, liveIDs: [id])
                                              && LibraryDeletionJournal.removesIDKeyedFiles(for: stored, liveIDs: []), label)
                }
            }
        }
    }

    func testArchiveCompletenessFollowsMissingFilesAndLegacyRoundTrips() throws {
        try readerPropertyCases(seed: 0xa2c4_1e04, count: 80) { random, _ in
            let count = random.int(1...8)
            var missing: [UUID] = []
            let books: [LibraryBackupSnapshot.BookEntry] = (1...count).map { index in
                let id = readerPropertyID(index)
                let hasFile = random.int(0...2) != 0
                if !hasFile { missing.append(id) }
                return .init(bookID: id, title: "Book \(index)", fileSizeBytes: UInt64(index), preferredEncodingID: nil,
                             progress: nil, bookmarks: [], archiveFilePath: hasFile ? "books/\(index).txt" : nil)
            }
            var snapshot = LibraryBackupSnapshot(books: random.shuffled(books), viewerSettings: .init())
            if !missing.isEmpty { snapshot.missingBookFiles = missing.map { .init(bookID: $0, reason: .changed) } }
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: snapshot.encodedJSON()) as? [String: Any])
            for legacy in [false, true] {
                if legacy { json.removeValue(forKey: "missingBookFiles") }
                let restored = try LibraryBackupSnapshot.decode(fromJSON: JSONSerialization.data(withJSONObject: json))
                try requireReaderProperty(Set(restored.archiveMissingBookIDs) == Set(missing)
                                          && restored.isCompleteArchive == missing.isEmpty,
                                          "archive completeness disagrees with files")
                try requireReaderProperty(restored.missingBookFiles == (legacy ? nil : snapshot.missingBookFiles),
                                          "explicit failure information did not survive")
            }
        }
    }

    func testNaturalLibraryNavigationIsStableAcrossReorderingAndVaultMembership() throws {
        try readerPropertyCases(seed: 0xb008_e195, count: 100) { random, _ in
            let count = random.int(2...12)
            let startsAt = random.int(1...9)
            let numbers = Array(startsAt..<(startsAt + count))
            let folder = readerPropertyID(100)
            for inSeries in [false, true] {
                let ordered = numbers.map { number -> Book in
                    var book = Book(id: readerPropertyID(number), title: "Volume \(number)", format: .plainText,
                                    relativePath: "\(number).txt", fileSizeBytes: 1)
                    book.folderID = inSeries && number % 2 == 0 ? nil : folder
                    book.seriesTitle = inSeries ? " Ｓ Ｅ Ｒ Ｉ Ｅ Ｓ " : nil
                    return book
                }
                var vault = Book(id: readerPropertyID(200), title: "Volume \(startsAt)", format: .plainText,
                                 relativePath: "private.txt", fileSizeBytes: 1)
                vault.folderID = folder
                vault.seriesTitle = "series"
                vault.isSecretVault = true
                let inputs = random.shuffled(ordered + [vault])
                for (index, book) in ordered.enumerated() {
                    let expectedPrevious = index > 0 ? ordered[index - 1].id : nil
                    let expectedNext = index + 1 < count ? ordered[index + 1].id : nil
                    let actual = BookNeighbors.around(book.id, in: inputs)
                    try requireReaderProperty(actual.previous?.id == expectedPrevious && actual.next?.id == expectedNext,
                                              "series=\(inSeries), current=\(book.title)")
                }
                try requireReaderProperty(BookNeighbors.around(vault.id, in: inputs) == .none, "vault crossed public boundary")
            }
        }
    }
}
