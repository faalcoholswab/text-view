import TextEngine
import XCTest

final class TTSVoiceFallbackTests: XCTestCase {
    private let voices: [TTSVoiceDescriptor] = [
        .init(identifier: "fr-book", languageCode: "fr-FR", quality: .default),
        .init(identifier: "us", languageCode: "en-US", quality: .default),
        .init(identifier: "gb", languageCode: "en-GB", quality: .enhanced),
        .init(identifier: "au", languageCode: "en-AU", quality: .premium),
    ]

    func testInstalledBookVoiceWinsRegardlessOfLanguage() {
        XCTAssertEqual(TTSVoiceFallback.select(
            bookVoiceID: "fr-book", preferredVoiceIDs: ["en": "gb"], textLanguage: "en-US", availableVoices: voices
        )?.identifier, "fr-book")
    }

    func testLocalePreferenceWinsOverLanguagePreferenceAndQuality() {
        XCTAssertEqual(TTSVoiceFallback.select(
            bookVoiceID: "removed", preferredVoiceIDs: ["en": "gb", "EN_us": "us"],
            textLanguage: " en-US ", availableVoices: voices
        )?.identifier, "us")
    }

    func testUnavailableOrWrongLanguagePreferencesFallBackToPrimaryLanguagePreference() {
        for exact in ["removed", "fr-book"] {
            XCTAssertEqual(TTSVoiceFallback.select(
                preferredVoiceIDs: ["en-US": exact, "en": "gb"], textLanguage: "en-US", availableVoices: voices
            )?.identifier, "gb")
        }
    }

    func testAutomaticFallbackChoosesQualityWithinLanguageBeforeLocale() {
        XCTAssertEqual(TTSVoiceFallback.select(
            preferredVoiceIDs: ["en": "removed"], textLanguage: "en-US", availableVoices: voices
        )?.identifier, "au")
    }

    func testSameQualityPrefersRegionAndThenIdentifier() {
        let tied: [TTSVoiceDescriptor] = [
            .init(identifier: "a-gb", languageCode: "en-GB", quality: .premium),
            .init(identifier: "z-us", languageCode: "en_US", quality: .premium),
            .init(identifier: "b-us", languageCode: "en-us", quality: .premium),
        ]
        for voices in [tied, Array(tied.reversed())] {
            XCTAssertEqual(TTSVoiceFallback.select(textLanguage: "en-US", availableVoices: voices)?.identifier, "b-us")
        }
    }

    func testExplicitScriptMismatchDoesNotOverrideCompatibleVoice() {
        let chinese: [TTSVoiceDescriptor] = [
            .init(identifier: "simplified", languageCode: "zh-Hans-CN", quality: .premium),
            .init(identifier: "traditional", languageCode: "zh-Hant-TW", quality: .default),
        ]
        XCTAssertEqual(TTSVoiceFallback.select(
            preferredVoiceIDs: ["zh": "simplified"], textLanguage: "zh-Hant-HK", availableVoices: chinese
        )?.identifier, "traditional")
    }

    func testNoCompatibleVoiceReturnsNilForSystemDefault() {
        for code in ["ko-KR", "", "en--US"] {
            XCTAssertNil(TTSVoiceFallback.select(textLanguage: code, availableVoices: voices))
        }
        XCTAssertNil(TTSVoiceFallback.select(textLanguage: "en-US", availableVoices: []))
    }
}
