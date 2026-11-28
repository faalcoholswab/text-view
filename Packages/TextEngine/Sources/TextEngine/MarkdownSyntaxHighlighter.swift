import Foundation

/// Token colouring for fenced code: a single-pass lexer per language (comments, strings,
/// numbers, keywords, literals, types, function calls, variables / attributes). Output is
/// escaped XHTML with `<span class="tok-…">` around tokens; the text itself is unchanged.
public enum SyntaxHighlighter {
    public struct Language: Sendable, Hashable {
        public let name: String
        let keywords: Set<String>
        let literals: Set<String>
        let types: Set<String>
        let lineComments: [String]
        let blockComment: (open: String, close: String)?
        let quotes: Set<Unicode.Scalar>
        /// `"""` / `'''` strings.
        let tripleQuotes: Bool
        /// Backtick strings may span lines (JavaScript templates).
        let multilineBackticks: Bool
        let caseInsensitive: Bool
        /// Identifiers starting with an uppercase letter are types.
        let capitalizedTypes: Bool
        /// `$name` / `${…}` variables.
        let dollarVariables: Bool
        /// `@name` attributes / decorators.
        let atAttributes: Bool
        /// `#` comments only at a word start (shells).
        let hashCommentsAtWordStart: Bool
        /// Strings followed by `:` are object keys (JSON).
        let keyStrings: Bool
        /// `'a` lifetimes rather than strings unless closed right away (Rust).
        let lifetimes: Bool

        public static func == (lhs: Language, rhs: Language) -> Bool { lhs.name == rhs.name }
        public func hash(into hasher: inout Hasher) { hasher.combine(name) }
    }

    /// The language a fence info string names (`swift`, `py`, `ts`, `sh`, …), or nil.
    public static func language(named name: String) -> Language? {
        switch name.lowercased() {
        case "swift": return swift
        case "python", "py", "python3": return python
        case "javascript", "js", "jsx", "mjs", "cjs": return javascript
        case "typescript", "ts", "tsx": return typescript
        case "json", "jsonc", "json5": return json
        case "sql", "mysql", "postgresql", "postgres", "sqlite": return sql
        case "bash", "sh", "shell", "zsh", "console": return bash
        case "c", "h", "cpp", "c++", "cc", "hpp", "objc", "objective-c": return c
        case "go", "golang": return go
        case "rust", "rs": return rust
        default: return nil
        }
    }

    public static func highlight(_ code: String, language: Language) -> String {
        var output = MDOutput(remaining: Int.max)
        highlight(code, language: language, into: &output)
        return output.html
    }

    static func highlight(_ code: String, language: Language, into html: inout MDOutput) {
        let s = Array(code.unicodeScalars)
        var plain = String.UnicodeScalarView()
        func flushPlain() {
            guard !plain.isEmpty else { return }
            html.escaped(String(plain))
            plain = String.UnicodeScalarView()
        }
        func emit(_ cls: String, _ range: Range<Int>) {
            flushPlain()
            html += "<span class=\"tok-\(cls)\">"
            html.escaped(String(String.UnicodeScalarView(s[range])))
            html += "</span>"
        }
        func starts(_ token: String, at index: Int) -> Bool {
            var position = index
            for scalar in token.unicodeScalars {
                guard position < s.count, s[position] == scalar else { return false }
                position += 1
            }
            return true
        }
        func lineEnd(from index: Int) -> Int {
            var end = index
            while end < s.count, s[end] != "\n" { end += 1 }
            return end
        }
        var index = 0
        while index < s.count {
            guard !html.exceeded else { return }
            let c = s[index]
            // Comments.
            if let comment = language.lineComments.first(where: { starts($0, at: index) }),
               !language.hashCommentsAtWordStart || index == 0 || isSpace(s[index - 1]) {
                _ = comment
                let end = lineEnd(from: index)
                emit("com", index..<end)
                index = end
                continue
            }
            if let block = language.blockComment, starts(block.open, at: index) {
                var end = index + block.open.unicodeScalars.count
                while end < s.count, !starts(block.close, at: end) { end += 1 }
                end = min(s.count, end + block.close.unicodeScalars.count)
                emit("com", index..<end)
                index = end
                continue
            }
            // Strings.
            if language.quotes.contains(c) {
                if language.lifetimes, c == "'", !isCharLiteral(s, at: index) {
                    let end = identifierEnd(s, from: index + 1)
                    emit("attr", index..<max(index + 1, end))
                    index = max(index + 1, end)
                    continue
                }
                let end = stringEnd(s, at: index, language: language)
                var cls = "str"
                if language.keyStrings {
                    var next = end
                    while next < s.count, isSpace(s[next]), s[next] != "\n" { next += 1 }
                    if next < s.count, s[next] == ":" { cls = "key" }
                }
                emit(cls, index..<end)
                index = end
                continue
            }
            // Numbers.
            if isDigit(c) || (c == "." && index + 1 < s.count && isDigit(s[index + 1])),
               index == 0 || !isIdentifierPart(s[index - 1]) {
                var end = index + 1
                while end < s.count {
                    let next = s[end]
                    if isIdentifierPart(next) || next == "." {
                        end += 1
                    } else if (next == "+" || next == "-"), s[end - 1] == "e" || s[end - 1] == "E", !starts("0x", at: index) {
                        end += 1
                    } else {
                        break
                    }
                }
                emit("num", index..<end)
                index = end
                continue
            }
            // Variables and attributes.
            if language.dollarVariables, c == "$", index + 1 < s.count {
                var end = index + 1
                if s[end] == "{" {
                    while end < s.count, s[end] != "}", s[end] != "\n" { end += 1 }
                    end = min(s.count, end + 1)
                } else if isIdentifierStart(s[end]) {
                    end = identifierEnd(s, from: end)
                } else if isDigit(s[end]) || "@#?!$*-".unicodeScalars.contains(s[end]) {
                    end += 1
                }
                if end > index + 1 {
                    emit("var", index..<end)
                    index = end
                    continue
                }
            }
            if language.atAttributes, c == "@", index + 1 < s.count, isIdentifierStart(s[index + 1]) {
                let end = identifierEnd(s, from: index + 1)
                emit("attr", index..<end)
                index = end
                continue
            }
            // Words.
            if isIdentifierStart(c), index == 0 || !isIdentifierPart(s[index - 1]) {
                let end = identifierEnd(s, from: index)
                let word = String(String.UnicodeScalarView(s[index..<end]))
                let key = language.caseInsensitive ? word.lowercased() : word
                if language.keywords.contains(key) {
                    emit("kw", index..<end)
                } else if language.literals.contains(key) {
                    emit("lit", index..<end)
                } else if language.types.contains(key) || (language.capitalizedTypes && c.properties.isUppercase) {
                    emit("type", index..<end)
                } else {
                    var next = end
                    while next < s.count, s[next] == " " { next += 1 }
                    if next < s.count, s[next] == "(" {
                        emit("fn", index..<end)
                    } else {
                        flushPlain()
                        html.escaped(word)
                    }
                }
                index = end
                continue
            }
            plain.append(c)
            index += 1
        }
        flushPlain()
    }

    // MARK: Lexing helpers

    private static func isSpace(_ c: Unicode.Scalar) -> Bool { c == " " || c == "\t" || c == "\n" || c == "\r" }
    private static func isDigit(_ c: Unicode.Scalar) -> Bool { ("0"..."9").contains(c) }

    private static func isIdentifierStart(_ c: Unicode.Scalar) -> Bool {
        c == "_" || ("a"..."z").contains(c) || ("A"..."Z").contains(c) || (c.value > 0x7F && c.properties.isAlphabetic)
    }

    private static func isIdentifierPart(_ c: Unicode.Scalar) -> Bool { isIdentifierStart(c) || isDigit(c) }

    private static func identifierEnd(_ s: [Unicode.Scalar], from start: Int) -> Int {
        var end = start
        while end < s.count, isIdentifierPart(s[end]) { end += 1 }
        return end
    }

    /// `'a'`, `'\n'`, `'\u{1F600}'`: a Rust char literal rather than a lifetime.
    private static func isCharLiteral(_ s: [Unicode.Scalar], at index: Int) -> Bool {
        guard index + 2 < s.count else { return false }
        if s[index + 1] == "\\" {
            var end = index + 2
            while end < s.count, end - index <= 12, s[end] != "'" { end += 1 }
            return end < s.count && s[end] == "'"
        }
        return s[index + 2] == "'"
    }

    /// The index after the string starting at `index`; an unterminated string ends at the line end.
    private static func stringEnd(_ s: [Unicode.Scalar], at index: Int, language: Language) -> Int {
        let quote = s[index]
        if language.tripleQuotes, index + 2 < s.count, s[index + 1] == quote, s[index + 2] == quote {
            var end = index + 3
            while end + 2 < s.count, !(s[end] == quote && s[end + 1] == quote && s[end + 2] == quote) {
                end += s[end] == "\\" ? 2 : 1
            }
            return min(s.count, end + 3)
        }
        let multiline = quote == "`" && language.multilineBackticks
        var end = index + 1
        while end < s.count {
            let c = s[end]
            if c == "\\", language.name != "sql" {
                end += 2
                continue
            }
            if c == quote { return end + 1 }
            if c == "\n", !multiline { return end }
            end += 1
        }
        return s.count
    }

    // MARK: Languages

    private static func words(_ text: String) -> Set<String> {
        Set(text.split(separator: " ").map(String.init))
    }

    private static func make(
        _ name: String, keywords: String, literals: String = "true false", types: String = "",
        lineComments: [String] = ["//"], blockComment: (String, String)? = ("/*", "*/"), quotes: String = "\"'",
        tripleQuotes: Bool = false, multilineBackticks: Bool = false, caseInsensitive: Bool = false,
        capitalizedTypes: Bool = false, dollarVariables: Bool = false, atAttributes: Bool = false,
        hashCommentsAtWordStart: Bool = false, keyStrings: Bool = false, lifetimes: Bool = false
    ) -> Language {
        Language(
            name: name, keywords: words(keywords), literals: words(literals), types: words(types),
            lineComments: lineComments, blockComment: blockComment.map { (open: $0.0, close: $0.1) },
            quotes: Set(quotes.unicodeScalars), tripleQuotes: tripleQuotes, multilineBackticks: multilineBackticks,
            caseInsensitive: caseInsensitive, capitalizedTypes: capitalizedTypes, dollarVariables: dollarVariables,
            atAttributes: atAttributes, hashCommentsAtWordStart: hashCommentsAtWordStart, keyStrings: keyStrings,
            lifetimes: lifetimes
        )
    }

    static let swift = make(
        "swift",
        keywords: "associatedtype class deinit enum extension fileprivate func import init inout internal let open operator "
            + "private precedencegroup protocol public rethrows static struct subscript typealias var break case catch continue "
            + "default defer do else fallthrough for guard if in repeat return throw switch where while as is try await async "
            + "throws some any actor nonisolated isolated mutating nonmutating lazy weak unowned final override required "
            + "convenience dynamic indirect get set willSet didSet self Self super consuming borrowing macro",
        literals: "true false nil",
        types: "Int Double Float String Bool Character Array Dictionary Set Optional Void Any AnyObject Error",
        quotes: "\"", tripleQuotes: true, capitalizedTypes: true, atAttributes: true
    )

    static let python = make(
        "python",
        keywords: "and as assert async await break class continue def del elif else except finally for from global if "
            + "import in is lambda nonlocal not or pass raise return try while with yield match case print self",
        literals: "True False None",
        types: "int float str bool list dict set tuple bytes object type range Exception",
        lineComments: ["#"], blockComment: nil, tripleQuotes: true, atAttributes: true
    )

    private static let javascriptKeywords = "break case catch class const continue debugger default delete do else export "
        + "extends finally for function if import in instanceof let new return super switch this throw try typeof var void "
        + "while with yield async await of static get set from as"

    static let javascript = make(
        "javascript", keywords: javascriptKeywords, literals: "true false null undefined NaN Infinity",
        types: "Array Object String Number Boolean Promise Map Set Date RegExp Error JSON Math Symbol",
        quotes: "\"'`", multilineBackticks: true, dollarVariables: false, atAttributes: true
    )

    static let typescript = make(
        "typescript",
        keywords: javascriptKeywords + " interface type enum implements namespace declare abstract private protected public "
            + "readonly keyof infer is satisfies module",
        literals: "true false null undefined NaN Infinity",
        types: "string number boolean any unknown never void object bigint symbol Array Promise Record Partial Readonly Map Set",
        quotes: "\"'`", multilineBackticks: true, capitalizedTypes: true, atAttributes: true
    )

    static let json = make(
        "json", keywords: "", literals: "true false null", lineComments: [], blockComment: nil, quotes: "\"", keyStrings: true
    )

    static let sql = make(
        "sql",
        keywords: "select from where and or not insert into values update set delete create table drop alter add column "
            + "index view primary key foreign references join inner left right outer full cross on as group by order having "
            + "limit offset union all distinct case when then else end is in like between exists null default unique check "
            + "constraint asc desc with returning begin commit rollback transaction if replace trigger database schema grant",
        literals: "true false",
        types: "int integer bigint smallint text varchar char boolean date timestamp real float double numeric decimal blob serial",
        lineComments: ["--"], quotes: "'\"", caseInsensitive: true
    )

    static let bash = make(
        "bash",
        keywords: "if then else elif fi case esac for while until do done in function return break continue local export "
            + "readonly declare unset shift source exit set trap eval exec alias select time",
        literals: "true false",
        types: "echo printf cd ls grep sed awk cat mkdir rm cp mv chmod chown curl git sudo test read",
        lineComments: ["#"], blockComment: nil, quotes: "\"'", dollarVariables: true, hashCommentsAtWordStart: true
    )

    static let c = make(
        "c",
        keywords: "auto break case const continue default do else enum extern for goto if inline register restrict return "
            + "sizeof static struct switch typedef union volatile while class namespace template typename public private "
            + "protected virtual override new delete this using try catch throw constexpr nullptr_t include define ifdef "
            + "ifndef endif pragma",
        literals: "true false NULL nullptr",
        types: "int char short long float double void signed unsigned bool size_t uint8_t uint16_t uint32_t uint64_t "
            + "int8_t int16_t int32_t int64_t FILE std string vector",
        quotes: "\"'"
    )

    static let go = make(
        "go",
        keywords: "break case chan const continue default defer else fallthrough for func go goto if import interface map "
            + "package range return select struct switch type var",
        literals: "true false nil iota",
        types: "int int8 int16 int32 int64 uint uint8 uint16 uint32 uint64 uintptr float32 float64 complex64 complex128 "
            + "string bool byte rune error any",
        quotes: "\"'`", multilineBackticks: true
    )

    static let rust = make(
        "rust",
        keywords: "as async await break const continue crate dyn else enum extern fn for if impl in let loop match mod move "
            + "mut pub ref return self Self static struct super trait type unsafe use where while macro_rules",
        literals: "true false None Some Ok Err",
        types: "i8 i16 i32 i64 i128 isize u8 u16 u32 u64 u128 usize f32 f64 bool char str String Vec Option Result Box",
        quotes: "\"'", capitalizedTypes: true, lifetimes: true
    )
}
