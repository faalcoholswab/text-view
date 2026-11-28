import Foundation

// From the repository root:
// docker run --rm -v "$PWD:/repo" -w /repo swift:6.0-bookworm bash -ec \
//   'swiftc -swift-version 6 App/TTSSpeechBoundary.swift Tests/TTSSpeechBoundaryCheck.swift -o /tmp/tts-boundary && /tmp/tts-boundary'
@main
enum TTSSpeechBoundaryCheck {
    static func main() {
        // Each expected prefix includes the character at which the utterance should end.
        let cases = [
            ("short lowercase wrap", "We walked\nalong the river.\nThen we stopped.", "We walked\nalong the river."),
            ("short uppercase wrap", "We visited\nNew York last year.", "We visited\nNew York last year."),
            ("short Korean wrap", "그는 조용히\n문을 열었다.\n아무도 없었다.", "그는 조용히\n문을 열었다."),
            ("heading-shaped wrap", "Chapter one\nof this book ends here.", "Chapter one\nof this book ends here."),
            ("Markdown heading", "# Departure\nThe road was empty.", "# Departure\n"),
            ("chapter heading", "Chapter IV: The Long Journey Home\nWe walked.", "Chapter IV: The Long Journey Home\n"),
            ("Korean chapter heading", "제 2장\n그는 조용히 걸었다.", "제 2장\n"),
            ("unmarked heading before a blank line", "The Journey Home\n\nWe walked.", "The Journey Home\n"),
            ("paragraph without final punctuation", "The end of an unpunctuated paragraph\n \t\nA new paragraph.", "The end of an unpunctuated paragraph\n"),
            ("sentence-final punctuation and closing quote", "아무도 없었다…”\n그는 기다렸다.", "아무도 없었다…”\n"),
            ("decimal, CRLF and supplementary character", "🌙 Pi is 3.14\r\nand it is irrational.", "🌙 Pi is 3.14\r\nand it is irrational."),
        ]
        var failed = false
        for (name, text, expected) in cases {
            let boundary = TTSSpeechBoundary.first(
                in: text, from: text.startIndex, to: text.endIndex, startsAtLineBeginning: true
            )
            let actual = boundary.map { String(text[...$0]) }
            if actual?.utf16.count != expected.utf16.count || actual != expected {
                print("FAIL \(name): expected \(expected.debugDescription), got \(String(reflecting: actual))")
                failed = true
            }
        }
        if failed { exit(EXIT_FAILURE) }
        print("PASS \(cases.count) TTS boundary fixtures")
    }
}
