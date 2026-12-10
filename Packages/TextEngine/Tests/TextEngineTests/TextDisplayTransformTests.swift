import Foundation
import XCTest
import TextEngine

final class TextDisplayTransformTests: XCTestCase {
    private typealias Transform = TextDisplayTransform
    private typealias Rule = Transform.ReplacementRule

    func testIdentityPreservesTheExactInput() {
        let input = " e\u{301}\t\r\n\r\n“불🔥”　\n"
        let options = Transform.Options(replacementRules: [Rule(pattern: "", replacement: "", isEnabled: false)])
        let output = Transform.apply(to: input, options: options)
        XCTAssertTrue(options.isIdentity)
        XCTAssertEqual(Array(output.text.utf8), Array(input.utf8))
        XCTAssertFalse(output.textWasMutated)
        XCTAssertTrue(output.dialogueSpans.isEmpty)
        XCTAssertTrue(output.bionicBoldSpans.isEmpty)
        XCTAssertEqual(output.appliedReplacementCount, 0)
        XCTAssertEqual(output.skippedInvalidRules, 0)
    }

    func testIdentityCapturePreservesEveryUTF16CursorIncludingLayoutContext() {
        let input = "한글🔥e\u{301}"
        let offsets: [UInt64] = [11, 14, 17, 17, 21, 22]
        let options = Transform.Options(replacementRules: [Rule(pattern: ".+", replacement: "$0", isRegex: true)])
        for count in [4, offsets.count] {
            let end = count == offsets.count ? 24 : offsets[count]
            let source = TextDisplayWindow(
                units: Array(input.utf16), offsets: offsets, beginsParagraph: true, firstByte: 11,
                endByte: end, navigableCount: count
            )
            let output = source.applying(options)
            XCTAssertEqual(output.units, Array(input.utf16))
            XCTAssertEqual(output.offsets, offsets)
            XCTAssertEqual(output.navigableCount, count)
            XCTAssertEqual((0...count).map { output.sourceByte(atCursor: $0) }, Array(offsets.prefix(count)) + [end])
        }
    }

    func testMappedWindowKeepsNarrationAndDialogueAtTheirOriginalBytes() {
        let input = "가 \t\r\n“🔥”　\r\n끝"
        let source = TextDisplayWindow(
            units: Array(input.utf16), offsets: [0, 3, 4, 5, 6, 7, 10, 10, 14, 17, 20, 21, 22],
            beginsParagraph: true, firstByte: 0, endByte: 25
        )
        let options = Transform.Options(
            blankLineMode: .singleBetweenParagraphs, trimTrailingWhitespace: true, spaceAroundDialogue: true,
            replacementRules: [Rule(pattern: "가", replacement: "나무")]
        )
        let output = source.applying(options)
        XCTAssertEqual(String(decoding: output.units, as: UTF16.self), "나무\r\n\r\n“🔥”\r\n\r\n끝")
        XCTAssertEqual(output.offsets, [0, 0, 5, 6, 7, 7, 7, 10, 10, 14, 20, 21, 22, 22, 22])
        for (before, after, byte) in [(5, 6, 7), (6, 7, 10), (7, 8, 10), (8, 9, 14), (12, 14, 22)] {
            XCTAssertEqual(source.sourceByte(atCursor: before), UInt64(byte))
            XCTAssertEqual(output.sourceByte(atCursor: after), UInt64(byte))
        }
        XCTAssertEqual(output.sourceByte(atCursor: output.navigableCount), 25)
    }

    func testMappedCleanupOptionsKeepUnitsOffsetsAndLookaheadInSync() {
        let input = "\n\n나레이션　 \t\n\n\n“불🔥” \n끝"
        var sourceByte: UInt64 = 11
        let offsets = input.unicodeScalars.flatMap { scalar in
            let text = String(scalar)
            defer { sourceByte += UInt64(text.utf8.count) }
            return Array(repeating: sourceByte, count: text.utf16.count)
        }
        let window = TextDisplayWindow(
            units: Array(input.utf16), offsets: offsets, beginsParagraph: true, firstByte: 11, endByte: sourceByte
        )
        let dialogueStart = Array("\n\n나레이션　 \t\n\n\n".utf16).count
        let lookaheadWindow = TextDisplayWindow(
            units: window.units, offsets: offsets, beginsParagraph: true, firstByte: 11,
            endByte: offsets[dialogueStart], navigableCount: dialogueStart
        )
        let replacements: [[Rule]] = [[], [
            Rule(pattern: "나레이션", replacement: "말"),
            Rule(pattern: "끝", replacement: "마지막 장"),
            Rule(pattern: "(불)(🔥)", replacement: "$2$1", isRegex: true),
            Rule(pattern: "(?=마지막)", replacement: "그리고 ", isRegex: true)
        ]]
        for mode in Transform.BlankLineMode.allCases {
            for trim in [false, true] {
                for space in [false, true] {
                    for rules in replacements {
                        let options = Transform.Options(
                            blankLineMode: mode, trimTrailingWhitespace: trim, spaceAroundDialogue: space,
                            replacementRules: rules
                        )
                        let output = window.applying(options)
                        let lookahead = lookaheadWindow.applying(options)
                        XCTAssertEqual(output.units, Array(Transform.apply(to: input, options: options).text.utf16))
                        XCTAssertEqual(lookahead.units, output.units)
                        XCTAssertEqual(lookahead.offsets, output.offsets)
                        XCTAssertEqual(output.units.count, output.offsets.count)
                        XCTAssertEqual(output.offsets, output.offsets.sorted())
                        XCTAssertEqual(output.navigableCount, output.units.count)
                        XCTAssertEqual(lookahead.navigableCount, output.offsets.filter { $0 < lookahead.endByte }.count)
                        XCTAssertEqual(lookahead.sourceByte(atCursor: lookahead.navigableCount), lookahead.endByte)
                    }
                }
            }
        }
    }

    func testReplacementAcrossBoundaryAndZeroWidthAtEndKeepTheirOwnAnchors() {
        let units = Array("가🔥나".utf16)
        let offsets: [UInt64] = [10, 13, 13, 17]
        let options = Transform.Options(replacementRules: [
            Rule(pattern: "(🔥)(나)", replacement: "$2-$1", isRegex: true),
            Rule(pattern: "$", replacement: "!", isRegex: true)
        ])
        let output = Transform.apply(units: units, byteOffsets: offsets, navigableCount: 3, options: options)
        XCTAssertEqual(String(decoding: output.units, as: UTF16.self), "가나-🔥!")
        XCTAssertEqual(output.offsets, [10, 13, 13, 13, 13, 13])
        XCTAssertEqual(output.navigableCount, 5)
        XCTAssertEqual(output.appliedReplacementCount, 2)
        XCTAssertEqual(output.skippedInvalidRules, 0)
        let full = Transform.apply(units: units, byteOffsets: offsets, options: options)
        XCTAssertEqual(full.navigableCount, 6)
    }

    func testMappedCleanupPreservesUnpairedUnitsAndClampsInvalidBoundaries() {
        let options = Transform.Options(
            trimTrailingWhitespace: true, replacementRules: [Rule(pattern: "�", replacement: "X")]
        )
        let output = Transform.apply(
            units: [0xD800, 0x20, 0x0A, 0xDC00], byteOffsets: [2, 4, 6, 8], navigableCount: -1, options: options
        )
        XCTAssertEqual(output.units, [0xD800, 0x0A, 0xDC00])
        XCTAssertEqual(output.offsets, [2, 6, 8])
        XCTAssertEqual(output.navigableCount, 0)
        XCTAssertEqual(output.skippedInvalidRules, 1)
        let mismatch = Transform.apply(units: [0x41], byteOffsets: [], options: options)
        XCTAssertEqual(mismatch.units, [])
        XCTAssertEqual(mismatch.offsets, [])
        XCTAssertEqual(mismatch.navigableCount, 0)
        let identity = Transform.apply(units: [0xD800], byteOffsets: [2], navigableCount: 9, options: .init())
        XCTAssertEqual(identity.units, [0xD800])
        XCTAssertEqual(identity.offsets, [2])
        XCTAssertEqual(identity.navigableCount, 1)
    }

    func testWindowIdentityAndEmptyCleanupPreserveWindowMetadata() {
        let window = TextDisplayWindow(
            units: Array("가🔥".utf16), offsets: [31, 34, 34], beginsParagraph: false,
            firstByte: 31, endByte: 34, navigableCount: 1
        )
        let presentationOnly = Transform.Options(
            highlightDialogue: true, bionicReadingEnabled: true,
            replacementRules: [Rule(pattern: "가", replacement: "나", isEnabled: false)]
        )
        XCTAssertFalse(presentationOnly.mutatesText)
        XCTAssertEqual(window.applying(presentationOnly), window)
        let empty = TextDisplayWindow(units: [], offsets: [], beginsParagraph: false, firstByte: 31, endByte: 34)
        let cleanup = Transform.Options(replacementRules: [Rule(pattern: "^", replacement: "가", isRegex: true)])
        XCTAssertEqual(empty.applying(cleanup), empty)
        XCTAssertEqual(empty.applying(cleanup).sourceByte(atCursor: 0), 34)
    }

    func testBlankLineModesPreserveLineEndingStyleAndAreIdempotent() {
        let cases: [(Transform.BlankLineMode, [String])] = [
            (.original, ["", "", "첫째", "둘째", "", "", "셋째", "", ""]),
            (.collapseExcess, ["", "첫째", "둘째", "", "셋째", "", ""]),
            (.singleBetweenParagraphs, ["첫째", "", "둘째", "", "셋째", ""]),
            (.stripAll, ["첫째", "둘째", "셋째", ""])
        ]
        for ending in ["\n", "\r\n"] {
            let input = ["", "", "첫째", "둘째", "", "", "셋째", "", ""].joined(separator: ending)
            for (mode, lines) in cases {
                let options = Transform.Options(blankLineMode: mode)
                let expected = lines.joined(separator: ending)
                let first = Transform.apply(to: input, options: options)
                XCTAssertEqual(first.text, expected, "\(mode), \(ending.debugDescription)")
                let second = Transform.apply(to: first.text, options: options)
                XCTAssertEqual(second.text, expected)
                XCTAssertFalse(second.textWasMutated)
            }
        }
    }

    func testTrailingWhitespaceTrimPreservesIndentAndMixedLineEndings() {
        let options = Transform.Options(trimTrailingWhitespace: true)
        let input = "  검　 \t\r\n\t불🔥　\n　\r마지막\t　"
        XCTAssertEqual(Transform.apply(to: input, options: options).text, "  검\r\n\t불🔥\n\r마지막")
    }

    func testTrailingWhitespaceTrimPreservesBOMOnNonblankLines() {
        let input = "앞\u{FEFF}뒤\u{FEFF}\u{2003}\r\n\u{FEFF}\n"
        let output = Transform.apply(to: input, options: .init(trimTrailingWhitespace: true))
        XCTAssertEqual(output.text, "앞\u{FEFF}뒤\u{FEFF}\r\n\n")
    }

    func testLineFormatStateMatchesWholeDocumentAtEverySplit() {
        let text = "\r\n\r\n앞\r\n\u{00A0}\r\n\u{2003}\r\n‘속마음’\u{2028}뒤\r\n\r\n"
        let configurations: [Transform.Options] = [
            .init(blankLineMode: .collapseExcess),
            .init(blankLineMode: .singleBetweenParagraphs),
            .init(trimTrailingWhitespace: true, spaceAroundDialogue: true)
        ]
        for input in [text, text + "끝\u{2003}"] {
            let units = Array(input.utf16)
            var byte: UInt64 = 0
            let offsets = input.unicodeScalars.map { scalar in
                defer { byte += UInt64(String(scalar).utf8.count) }
                return byte
            }
            for options in configurations {
                let expectedText = Transform.apply(to: input, options: options).text
                let expected = Transform.apply(units: units, byteOffsets: offsets, options: options)
                for split in 0...units.count {
                    var state = Transform.LineFormatState()
                    let first = Transform.apply(
                        to: String(decoding: units[..<split], as: UTF16.self), options: options,
                        lineState: &state, isFinal: false
                    )
                    let last = Transform.apply(
                        to: String(decoding: units[split...], as: UTF16.self), options: options, lineState: &state
                    )
                    XCTAssertEqual(first.text + last.text, expectedText)
                    XCTAssertEqual(state, .init())

                    let mappedFirst = Transform.apply(
                        units: Array(units[..<split]), byteOffsets: Array(offsets[..<split]),
                        options: options, lineState: &state, isFinal: false
                    )
                    let mappedLast = Transform.apply(
                        units: Array(units[split...]), byteOffsets: Array(offsets[split...]),
                        options: options, lineState: &state
                    )
                    XCTAssertEqual(mappedFirst.units + mappedLast.units, expected.units)
                    XCTAssertEqual(mappedFirst.offsets + mappedLast.offsets, expected.offsets)
                    XCTAssertEqual(mappedFirst.navigableCount + mappedLast.navigableCount, expected.navigableCount)
                    XCTAssertEqual(state, .init())
                }
            }
        }
    }

    func testSpacesStandaloneDialogueWithoutSpacingNarratedSpeechOrDoublingBlankLines() {
        let input = [
            "그가 말했다.", "“검을 내려놓아라.”", "", "그는 멈췄다.", "「시스템 알림」",
            "\"잠깐!\"", "‘조용히.’", "“좋아.” 「확인」", "그는 돌아섰다.",
            "“네.” 그가 “그래.” 하고 말했다."
        ].joined(separator: "\r\n")
        let expected = [
            "그가 말했다.", "", "“검을 내려놓아라.”", "", "그는 멈췄다.", "", "「시스템 알림」",
            "\"잠깐!\"", "‘조용히.’", "“좋아.” 「확인」", "", "그는 돌아섰다.",
            "“네.” 그가 “그래.” 하고 말했다."
        ].joined(separator: "\r\n")
        let options = Transform.Options(spaceAroundDialogue: true)
        let output = Transform.apply(to: input, options: options)
        XCTAssertEqual(output.text, expected)
        XCTAssertEqual(Transform.apply(to: output.text, options: options).text, expected)
    }

    func testDialogueOffsetsFollowMutatedTextAndDoNotOverlapNestedQuotes() throws {
        let input = "불🔥 “검 「시스템」 들어.” 『끝🔥』 \"잠깐!\" don't ‘한마디’\r\n"
        let options = Transform.Options(highlightDialogue: true, replacementRules: [
            Rule(pattern: "불", replacement: "불꽃")
        ])
        let output = Transform.apply(to: input, options: options)
        XCTAssertEqual(output.dialogueSpans.first?.location, 5)
        XCTAssertEqual(try slices(output.dialogueSpans, in: output.text),
                       ["“검 「시스템」 들어.”", "『끝🔥』", "\"잠깐!\"", "‘한마디’"])
    }

    func testCurlySingleQuotesHighlightThoughtsWithoutPairingASCIIApostrophes() throws {
        let output = Transform.apply(to: "‘속마음’ don't say can't", options: .init(highlightDialogue: true))
        XCTAssertEqual(try slices(output.dialogueSpans, in: output.text), ["‘속마음’"])
    }

    func testUnicodeBlankLinesCollapseAndResetUnclosedDialogue() {
        for space in ["\u{00A0}", "\u{FEFF}", "\u{2003}"] {
            let input = "“열린\n\(space)\n닫힌”"
            let highlighted = Transform.apply(to: input, options: .init(highlightDialogue: true))
            XCTAssertTrue(highlighted.dialogueSpans.isEmpty, space.debugDescription)
            let collapsed = Transform.apply(
                to: "“열린\n\n\(space)\n닫힌”", options: .init(blankLineMode: .collapseExcess)
            )
            XCTAssertEqual(collapsed.text, "“열린\n\n닫힌”", space.debugDescription)
        }
    }

    func testDialogueDoesNotCrossBlankParagraphsOrHighlightRunawayQuotes() throws {
        let input = "“열린\r\n　\r\n닫힌”\r\n「두\r\n줄🔥」\r\n“"
            + String(repeating: "🔥", count: 601) + "” 『다음』 “미완성 「살아남음」"
        let options = Transform.Options(highlightDialogue: true)
        let output = Transform.apply(to: input, options: options)
        XCTAssertEqual(try slices(output.dialogueSpans, in: output.text),
                       ["「두\r\n줄🔥」", "『다음』", "「살아남음」"])
        XCTAssertFalse(output.textWasMutated)
    }

    func testBionicOffsetsRespectGraphemeBoundariesAcrossScripts() throws {
        let input = "Alpha, be! 사랑합니다 가나다 가가가가가가가 日本語です 𠮷野 👩🏽‍🚀 e\u{301}x 👍🏻 𝔘x!"
        let options = Transform.Options(bionicReadingEnabled: true)
        let output = Transform.apply(to: input, options: options)
        XCTAssertEqual(try slices(output.bionicBoldSpans, in: output.text),
                       ["Al", "b", "사랑", "가", "가가가", "日本", "𠮷", "e\u{301}", "𝔘"])
        XCTAssertFalse(output.textWasMutated)
    }

    func testLiteralAndRegexRulesRunInOrderWithSafeCaptureTemplates() {
        let options = Transform.Options(replacementRules: [
            Rule(pattern: "왕.", replacement: "King"),
            Rule(pattern: "king", replacement: "$0", caseSensitive: true),
            Rule(pattern: "king", replacement: "$0", caseSensitive: false),
            Rule(pattern: #"\$0(🔥)?"#, replacement: #"<$1>:\$$9"#, isRegex: true),
            Rule(pattern: "왕", replacement: "왕자", isEnabled: false)
        ])
        let output = Transform.apply(to: "왕.🔥 왕. 왕!", options: options)
        XCTAssertEqual(output.text, "<🔥>:$ <>:$ 왕!")
        XCTAssertEqual(output.appliedReplacementCount, 6)
        XCTAssertTrue(output.textWasMutated)
    }

    func testValidationRejectsMalformedAndRiskyRulesButAcceptsClassAndEscapeSyntax() {
        assertInvalid("", as: .emptyPattern)
        assertInvalid(String(repeating: "가", count: 201), as: .patternTooLong(max: 200))
        for pattern in ["(a+)+", "(.+)*", #"(\w+)+"#, "(?:가|가가)+", "(?x) (가+ )  {2,}"] {
            assertInvalid(pattern, as: .nestedQuantifierRisk)
        }
        let valid = Rule(pattern: #"(?:[(+)]\+)+"#, replacement: "!", isRegex: true)
        let options = Transform.Options(replacementRules: [
            Rule(pattern: "[", replacement: "!", isRegex: true),
            Rule(pattern: "(a+)+", replacement: "!", isRegex: true),
            valid
        ])
        if case .failure(let error) = Transform.validate(valid) { XCTFail("Valid rule: \(error)") }
        let output = Transform.apply(to: "(+ 가", options: options)
        XCTAssertEqual(output.text, "! 가")
        XCTAssertEqual(output.skippedInvalidRules, 2)
        XCTAssertEqual(output.appliedReplacementCount, 1)
    }

    func testRuleUTF16LimitsRejectOverlongSingleGraphemesAndAcceptCombiningTextAtTheLimits() {
        let combining = "\u{301}"
        let longPattern = "e" + String(repeating: combining, count: 800)
        let longReplacement = "e" + String(repeating: combining, count: 1_600)
        let rejected = [
            Rule(pattern: longPattern, replacement: "!", isRegex: true),
            Rule(pattern: "a", replacement: longReplacement, isRegex: true),
        ]
        XCTAssertThrowsError(try Transform.validate(rejected[0]).get()) { error in
            XCTAssertEqual(error as? Transform.RuleValidationError, .patternUTF16TooLong(max: 800))
        }
        XCTAssertThrowsError(try Transform.validate(rejected[1]).get()) { error in
            XCTAssertEqual(error as? Transform.RuleValidationError, .replacementTooLong(max: 1_600))
        }
        let rejectedOutput = Transform.apply(
            to: longPattern + "a", options: .init(replacementRules: rejected)
        )
        XCTAssertEqual(Array(rejectedOutput.text.utf16), Array((longPattern + "a").utf16))
        XCTAssertEqual(rejectedOutput.skippedInvalidRules, 2)
        XCTAssertEqual(rejectedOutput.appliedReplacementCount, 0)

        let pattern = String(repeating: "한\u{301}\u{302}\u{303}", count: 200)
        let replacement = String(repeating: "🔥\u{301}\u{302}", count: 400)
        let valid = Rule(pattern: pattern, replacement: replacement, isRegex: true)
        if case .failure(let error) = Transform.validate(valid) { XCTFail("Rejected bounded rule: \(error)") }
        let output = Transform.apply(to: pattern, options: .init(replacementRules: [valid]))
        XCTAssertEqual(Array(output.text.utf16), Array(replacement.utf16))
        XCTAssertEqual(output.skippedInvalidRules, 0)
        XCTAssertEqual(output.appliedReplacementCount, 1)
    }

    func testMatchLimitAppliesToZeroWidthMatches() {
        let options = Transform.Options(replacementRules: [
            Rule(pattern: "(?=가)", replacement: "나", isRegex: true)
        ])
        let output = Transform.apply(to: String(repeating: "가", count: 2_010), options: options)
        XCTAssertEqual(output.appliedReplacementCount, 2_000)
        XCTAssertEqual(output.text, String(repeating: "나가", count: 2_000) + String(repeating: "가", count: 10))
    }

    func testValidationRejectsRepeatedUnsafeGroupsWithFixedCountsAboveOne() {
        assertInvalid("(.*a){20}", as: .nestedQuantifierRisk)
        assertInvalid("(?x)(.*a){ 02 }", as: .nestedQuantifierRisk)
        for pattern in ["(.*a){0}", "(.*a){1}", "(a){20}"] {
            let result = Transform.validate(Rule(pattern: pattern, replacement: "!", isRegex: true))
            if case .failure(let error) = result { XCTFail("Valid rule \(pattern): \(error)") }
        }
    }

    func testExpansionBudgetIsSharedAcrossRulesAndDoesNotPartiallyInsertACapture() {
        let input = String(repeating: "가", count: 500)
        let options = Transform.Options(replacementRules: [
            Rule(pattern: "가+", replacement: String(repeating: "$0", count: 130), isRegex: true),
            Rule(pattern: "가+", replacement: "$0$0", isRegex: true),
            Rule(pattern: "가", replacement: "나")
        ])
        let output = Transform.apply(to: input, options: options)
        XCTAssertEqual(output.appliedReplacementCount, 2_001)
        XCTAssertEqual(output.text, String(repeating: "나", count: 2_000) + String(repeating: "가", count: 63_000))
        XCTAssertLessThanOrEqual(output.text.utf16.count, input.utf16.count + 65_536)
    }

    func testRegexWorkBudgetSkipsRunawayRulesIdenticallyOnEveryCall() {
        let input = String(repeating: "x", count: 600) + "\nend"
        let options = Transform.Options(replacementRules: [
            Rule(pattern: "x*x*x*x*x*y", replacement: "", isRegex: true),
            Rule(pattern: "end$", replacement: "END", isRegex: true),
            Rule(pattern: "x", replacement: "w")
        ])
        let outputs = [DispatchQoS.QoSClass.userInteractive, .background, .utility].map { qos in
            DispatchQueue.global(qos: qos).sync { Transform.apply(to: input, options: options) }
        }
        for output in outputs {
            XCTAssertEqual(output.text, String(repeating: "w", count: 600) + "\nend")
            XCTAssertEqual(output.appliedReplacementCount, 600)
            XCTAssertEqual(output.skippedInvalidRules, 2)
        }
    }

    func testLinearRegexOnChunkSizedTextIsNotSkippedByWorkBudget() {
        let input = String(repeating: "ab ", count: 30_000)
        let options = Transform.Options(replacementRules: [Rule(pattern: "ab $", replacement: "end", isRegex: true)])
        let output = Transform.apply(to: input, options: options)
        XCTAssertEqual(output.text, String(repeating: "ab ", count: 29_999) + "end")
        XCTAssertEqual(output.skippedInvalidRules, 0)
    }

    func testUnanchoredWindowStartIsNotALineStart() {
        let text = "Chapter 1\nChapter 2"
        let units = Array(text.utf16)
        let offsets = (0..<units.count).map(UInt64.init)
        let start = Transform.Options(replacementRules: [Rule(pattern: "^Chapter", replacement: "Part", isRegex: true)])
        let lines = Transform.Options(replacementRules: [Rule(pattern: "(?m)^Chapter", replacement: "Part", isRegex: true)])

        let anchored = Transform.apply(units: units, byteOffsets: offsets, anchorBounds: true, options: start)
        XCTAssertEqual(String(decoding: anchored.units, as: UTF16.self), "Part 1\nChapter 2")
        XCTAssertEqual(anchored.appliedReplacementCount, 1)

        let unanchored = Transform.apply(units: units, byteOffsets: offsets, anchorBounds: false, options: start)
        XCTAssertEqual(String(decoding: unanchored.units, as: UTF16.self), text)
        XCTAssertEqual(unanchored.appliedReplacementCount, 0)

        let midLine = Transform.apply(units: units, byteOffsets: offsets, anchorBounds: false, options: lines)
        XCTAssertEqual(String(decoding: midLine.units, as: UTF16.self), "Chapter 1\nPart 2")
        XCTAssertEqual(midLine.offsets, (0...10).map(UInt64.init) + [10, 10, 10, 17, 18])
    }

    func testReplacementLengthAndRuleCountLimits() {
        let rules = [Rule(pattern: "가", replacement: String(repeating: "논", count: 401))]
            + Array(repeating: Rule(pattern: "없음", replacement: ""), count: 63)
            + [Rule(pattern: "나", replacement: "다")]
        let output = Transform.apply(to: "가나", options: .init(replacementRules: rules))
        XCTAssertEqual(output.text, String(repeating: "논", count: 400) + "나")
        XCTAssertEqual(output.appliedReplacementCount, 1)
    }

    func testCanonicallyEquivalentReplacementStillReportsExactMutation() {
        let options = Transform.Options(replacementRules: [Rule(pattern: "é", replacement: "e\u{301}")])
        let output = Transform.apply(to: "é", options: options)
        XCTAssertEqual(Array(output.text.utf8), [0x65, 0xCC, 0x81])
        XCTAssertTrue(output.textWasMutated)
    }

    func testKoreanWebNovelPerformanceWithEveryTransform() throws {
        let chapter = "무사는 무너진 성벽을 따라 조심스럽게 걸었다.　\t\r\n\r\n\r\n"
            + "“검을 내려놓아라.”\r\n그는 불꽃🔥 너머에서 웃었다. \r\n「시스템 알림」\r\n"
        let input = String(repeating: chapter, count: 100_000 / chapter.utf8.count)
        let options = Transform.Options(
            blankLineMode: .collapseExcess, trimTrailingWhitespace: true, spaceAroundDialogue: true,
            highlightDialogue: true, bionicReadingEnabled: true, replacementRules: [
                Rule(pattern: "무사", replacement: "검객"),
                Rule(pattern: "(시스템) 알림", replacement: "$1 메시지", isRegex: true)
            ]
        )
        let clock = ContinuousClock()
        let start = clock.now
        let output = Transform.apply(to: input, options: options)
        let elapsed = start.duration(to: clock.now)
        let parts = elapsed.components
        let milliseconds = Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
        print("TextDisplayTransform \(input.utf8.count) UTF-8 bytes: \(milliseconds) ms")
        XCTAssertLessThan(elapsed, .seconds(1))
        let expectedChapter = "검객는 무너진 성벽을 따라 조심스럽게 걸었다.\r\n\r\n"
            + "“검을 내려놓아라.”\r\n\r\n그는 불꽃🔥 너머에서 웃었다.\r\n\r\n「시스템 메시지」\r\n"
        let count = 100_000 / chapter.utf8.count
        XCTAssertEqual(output.text, Array(repeating: expectedChapter, count: count).joined(separator: "\r\n"))
        XCTAssertEqual(output.appliedReplacementCount, count * 2)
        XCTAssertEqual(output.skippedInvalidRules, 0)
        XCTAssertEqual(output.dialogueSpans.count, count * 2)
        XCTAssertEqual(try slices(output.bionicBoldSpans.prefix(3), in: output.text), ["검", "무", "성"])
    }

    private func assertInvalid(_ pattern: String, as expected: Transform.RuleValidationError) {
        switch Transform.validate(Rule(pattern: pattern, replacement: "", isRegex: true)) {
        case .success: XCTFail("Accepted invalid pattern: \(pattern)")
        case .failure(let error): XCTAssertEqual(error, expected, pattern)
        }
    }

    private func slices(
        _ spans: some Sequence<Transform.UTF16Span>, in text: String
    ) throws -> [String] {
        var end = 0
        return try spans.map { span in
            XCTAssertGreaterThanOrEqual(span.location, end)
            XCTAssertGreaterThan(span.length, 0)
            end = span.location + span.length
            XCTAssertLessThanOrEqual(end, text.utf16.count)
            let range = try XCTUnwrap(Range(NSRange(location: span.location, length: span.length), in: text))
            return String(text[range])
        }
    }
}
