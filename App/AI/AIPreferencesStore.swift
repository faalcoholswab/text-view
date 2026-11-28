import Foundation
import Observation

/// A translation target the app offers. `englishName` goes into language-model prompts.
struct AITranslationLanguage: Hashable, Identifiable, Sendable {
    let code: String
    let name: String
    let englishName: String

    var id: String { code }

    static let all: [AITranslationLanguage] = [
        .init(code: "ko", name: String(localized: "한국어"), englishName: "Korean"),
        .init(code: "en", name: String(localized: "영어"), englishName: "English"),
        .init(code: "ja", name: String(localized: "일본어"), englishName: "Japanese"),
        .init(code: "zh-Hans", name: String(localized: "중국어(간체)"), englishName: "Simplified Chinese"),
        .init(code: "zh-Hant", name: String(localized: "중국어(번체)"), englishName: "Traditional Chinese"),
        .init(code: "es", name: String(localized: "스페인어"), englishName: "Spanish"),
        .init(code: "fr", name: String(localized: "프랑스어"), englishName: "French"),
        .init(code: "de", name: String(localized: "독일어"), englishName: "German"),
        .init(code: "it", name: String(localized: "이탈리아어"), englishName: "Italian"),
        .init(code: "pt-BR", name: String(localized: "포르투갈어"), englishName: "Brazilian Portuguese"),
        .init(code: "ru", name: String(localized: "러시아어"), englishName: "Russian"),
        .init(code: "vi", name: String(localized: "베트남어"), englishName: "Vietnamese"),
        .init(code: "th", name: String(localized: "태국어"), englishName: "Thai"),
        .init(code: "id", name: String(localized: "인도네시아어"), englishName: "Indonesian"),
    ]

    static func named(_ code: String) -> AITranslationLanguage {
        all.first { $0.code == code } ?? all[0]
    }
}

/// How a translation is laid out beside the original.
enum AITranslationLayout: String, Codable, CaseIterable, Identifiable, Sendable {
    case sideBySide, interleaved

    var id: String { rawValue }

    var title: String {
        switch self {
        case .sideBySide: return String(localized: "나란히")
        case .interleaved: return String(localized: "문단마다 번갈아")
        }
    }
}

struct AIPreferences: Codable, Equatable, Sendable {
    var superResolutionEnabled = false
    var panelZoomEnabled = false
    var translationTargetLanguage = AIPreferences.defaultTargetLanguage
    var translationLayout: AITranslationLayout = .sideBySide

    static var defaultTargetLanguage: String {
        let preferred = Locale.preferredLanguages.first.map { Locale.Language(identifier: $0) }
        let code = preferred?.languageCode?.identifier ?? "ko"
        if code == "zh" {
            return preferred?.script?.identifier == "Hant" ? "zh-Hant" : "zh-Hans"
        }
        if code == "pt" { return "pt-BR" }
        return AITranslationLanguage.all.contains { $0.code == code } ? code : "ko"
    }

    init() {}

    init(from decoder: Decoder) throws {
        // Fields added later fall back to their defaults instead of discarding everything.
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AIPreferences()
        superResolutionEnabled = try container.decodeIfPresent(Bool.self, forKey: .superResolutionEnabled) ?? defaults.superResolutionEnabled
        panelZoomEnabled = try container.decodeIfPresent(Bool.self, forKey: .panelZoomEnabled) ?? defaults.panelZoomEnabled
        translationTargetLanguage = try container.decodeIfPresent(String.self, forKey: .translationTargetLanguage)
            ?? defaults.translationTargetLanguage
        // An unknown layout written by a newer build reads as the default.
        translationLayout = (try? container.decodeIfPresent(AITranslationLayout.self, forKey: .translationLayout))
            ?? defaults.translationLayout
    }
}

/// The AI feature preferences, kept apart from `ViewerSettings` in their own defaults key.
@MainActor
@Observable
final class AIPreferencesStore {
    static let shared = AIPreferencesStore()
    private static let defaultsKey = "ai.preferences.v1"

    var value: AIPreferences {
        didSet {
            guard value != oldValue, let data = try? JSONEncoder().encode(value) else { return }
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    private init() {
        value = UserDefaults.standard.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode(AIPreferences.self, from: $0) } ?? AIPreferences()
    }
}
