import Foundation
import XCTest
@testable import TextEngine

struct PropertySeed: RandomNumberGenerator, CustomStringConvertible {
    private let seed: UInt64
    private var state: UInt64

    init(_ seed: UInt64) {
        self.seed = seed
        self.state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }

    mutating func int(_ range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(next() % UInt64(range.count))
    }

    mutating func pick<T>(_ items: [T]) -> T {
        items[int(0...(items.count - 1))]
    }

    var description: String { "seed=0x" + String(seed, radix: 16) }
}

func propertyWords<T>(_ alphabet: [T], through length: Int) -> [[T]] {
    var level: [[T]] = [[]]
    var all = level
    for _ in 0..<length {
        level = level.flatMap { prefix in alphabet.map { prefix + [$0] } }
        all += level
    }
    return all
}

extension XCTestCase {
    func propertyDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }

    func propertyCheck(
        _ seed: PropertySeed, file: StaticString = #filePath, line: UInt = #line,
        _ body: () async throws -> Void
    ) async throws {
        do {
            try await body()
        } catch {
            XCTFail("\(seed): \(error)", file: file, line: line)
            throw error
        }
    }

    func propertyValue<T>(
        _ seed: PropertySeed, file: StaticString = #filePath, line: UInt = #line,
        _ body: () throws -> T
    ) throws -> T {
        do {
            return try body()
        } catch {
            XCTFail("\(seed): \(error)", file: file, line: line)
            throw error
        }
    }
}

func propertyFingerprint(_ size: UInt64, encoding: TextEncodingKind = .utf8, identity: String = "fixture") -> TextPaginationFingerprint {
    TextPaginationFingerprint(
        documentID: "property-book", fileSize: size, contentIdentity: identity, encodingID: encoding.rawValue,
        lineBreakMode: "preserve", typesetting: TextPageTypesettingKey(
            cutter: "test", pageWidth: 80, pageHeight: 120, fontName: "fixture", fontSize: 12,
            lineHeightMultiple: 1, kern: 0, paragraphSpacing: 0, firstLineIndent: 0, alignment: 0,
            hyphenationFactor: 0
        ), osVersionSalt: "fixture"
    )
}
