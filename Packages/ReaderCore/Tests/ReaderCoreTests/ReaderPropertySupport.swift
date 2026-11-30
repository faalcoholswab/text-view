import Foundation

struct ReaderPropertyRandom: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9e3779b97f4a7c15
        var value = state
        value = (value ^ (value >> 30)) &* 0xbf58476d1ce4e5b9
        value = (value ^ (value >> 27)) &* 0x94d049bb133111eb
        return value ^ (value >> 31)
    }

    mutating func int(_ range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(next() % UInt64(range.count))
    }

    mutating func shuffled<T>(_ values: [T]) -> [T] {
        var result = values
        for index in result.indices.dropFirst().reversed() {
            result.swapAt(index, int(0...index))
        }
        return result
    }
}

struct ReaderPropertyFailure: Error, CustomStringConvertible {
    let description: String
}

func requireReaderProperty(
    _ condition: @autoclosure () throws -> Bool, _ context: @autoclosure () -> String,
    file: StaticString = #fileID, line: UInt = #line
) throws {
    if try !condition() { throw ReaderPropertyFailure(description: "\(file):\(line): \(context())") }
}

func readerPropertyCases(
    seed: UInt64, count: Int, _ check: (inout ReaderPropertyRandom, String) throws -> Void
) throws {
    var stream = ReaderPropertyRandom(state: seed)
    for index in 0..<count {
        let caseSeed = stream.next()
        var sample = ReaderPropertyRandom(state: caseSeed)
        let label = "seed=0x\(String(seed, radix: 16)) case=\(index) caseSeed=0x\(String(caseSeed, radix: 16))"
        do { try check(&sample, label) }
        catch { throw ReaderPropertyFailure(description: "\(label): \(error)") }
    }
}

func readerPropertyID(_ value: Int) -> UUID {
    UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, UInt8(value >> 8), UInt8(value & 255)))
}

func readerPropertyReload<T: Codable>(_ value: T) throws -> T {
    try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value))
}
