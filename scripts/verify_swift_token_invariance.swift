import Foundation
@_spi(Testing) import SwiftParser
@_spi(RawSyntax) import SwiftSyntax

private struct SourcePair: Decodable {
    let path: String
    let head: Data
    let worktree: Data
}

private struct Token: Equatable, CustomStringConvertible {
    let kind: RawTokenKind
    let text: [UInt8]
    let literalContinuation: [UInt8]
    let diagnostic: String?
    let diagnosedSource: [UInt8]

    init(_ lexeme: Lexer.Lexeme) {
        kind = lexeme.rawTokenKind
        text = Array(lexeme.tokenText)
        // Swift's lexer stores escaped multiline-string newlines as trivia.
        literalContinuation = kind == .stringSegment ? Array(lexeme.trailingTriviaText) : []
        diagnostic = lexeme.diagnostic.map { String(describing: $0.kind) }
        diagnosedSource = diagnostic == nil ? [] : Array(lexeme.wholeText)
    }

    var description: String {
        let spelling = String(reflecting: String(decoding: text, as: UTF8.self))
        let continuation = literalContinuation.isEmpty
            ? "" : " + \(String(reflecting: String(decoding: literalContinuation, as: UTF8.self)))"
        let issue = diagnostic.map { " [\($0)]" } ?? ""
        return "\(kind) \(spelling)\(continuation)\(issue)"
    }
}

private func tokens(_ source: Data) -> [Token] {
    Array(source).withUnsafeBufferPointer { bytes in
        var tracker = LookaheadTracker()
        return withUnsafeMutablePointer(to: &tracker) { tracker in
            var lexer = Lexer.tokenize(bytes, lookaheadTracker: tracker)
            var result: [Token] = []
            // LexemeSequence continues yielding EOF; its first EOF can carry a diagnostic.
            while let lexeme = lexer.next() {
                result.append(Token(lexeme))
                if lexeme.rawTokenKind == .endOfFile { break }
            }
            return result
        }
    }
}

private func parse(_ source: Data) -> Syntax {
    Array(source).withUnsafeBufferPointer { Syntax(Parser.parse(source: $0)) }
}

private func syntaxDifference(_ head: Syntax, _ worktree: Syntax) -> String? {
    if head.kind != worktree.kind {
        return "HEAD \(head.kind); worktree \(worktree.kind)"
    }
    if let a = head.as(TokenSyntax.self), let b = worktree.as(TokenSyntax.self),
        a.tokenKind != b.tokenKind || a.presence != b.presence
    {
        return "HEAD \(a.presence) \(a.tokenKind); worktree \(b.presence) \(b.tokenKind)"
    }

    var headChildren = head.children(viewMode: .all).makeIterator()
    var worktreeChildren = worktree.children(viewMode: .all).makeIterator()
    while true {
        switch (headChildren.next(), worktreeChildren.next()) {
        case (nil, nil):
            return nil
        case (let a?, nil):
            return "HEAD has an additional \(a.kind) in \(head.kind)"
        case (nil, let b?):
            return "worktree has an additional \(b.kind) in \(worktree.kind)"
        case (let a?, let b?):
            if let difference = syntaxDifference(a, b) {
                return difference
            }
        }
    }
}

private func run() throws -> Int32 {
    let input = FileHandle.standardInput.readDataToEndOfFile()
    let pairs = try JSONDecoder().decode([SourcePair].self, from: input)
    var changed = 0
    for pair in pairs {
        let head = tokens(pair.head)
        let worktree = tokens(pair.worktree)
        if let (index, difference) = zip(head, worktree).enumerated().first(where: { $0.element.0 != $0.element.1 }) {
            let message = "\(pair.path): token \(index + 1) differs: HEAD \(difference.0); worktree \(difference.1)\n"
            FileHandle.standardError.write(Data(message.utf8))
            changed += 1
        } else if let difference = syntaxDifference(parse(pair.head), parse(pair.worktree)) {
            let message = "\(pair.path): syntax shape differs: \(difference)\n"
            FileHandle.standardError.write(Data(message.utf8))
            changed += 1
        }
    }
    if changed != 0 { return 1 }
    print("Swift tokens and syntax shape match HEAD in \(pairs.count) files (App, WatchApp, Extensions).")
    return 0
}

do {
    exit(try run())
} catch {
    FileHandle.standardError.write(Data("Cannot verify Swift tokens: \(error)\n".utf8))
    exit(2)
}
