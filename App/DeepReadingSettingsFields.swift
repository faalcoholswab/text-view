import AVFoundation
import DesignSystem
import MonetizationKit
import ReaderCore
import SwiftUI
import UIKit

@MainActor
struct ReaderSpeechVoiceSection: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var premiumVoices: [AVSpeechSynthesisVoice] = []
    @State private var selectedVoices: [String: String] = [:]

    private struct VoiceLanguageGroup: Identifiable {
        let id: String
        let title: String
        let voices: [AVSpeechSynthesisVoice]
    }

    private var languageGroups: [VoiceLanguageGroup] {
        let grouped = Dictionary(grouping: premiumVoices) { TTSReaderController.languageCode($0.language) }
        return grouped
            .filter { !$0.key.isEmpty }
            .map { code, voices in
                let title = Locale.current.localizedString(forLanguageCode: code) ?? code.uppercased()
                return VoiceLanguageGroup(id: code, title: title, voices: voices)
            }
            .sorted { lhs, rhs in
                let lhsKo = lhs.id == "ko"
                let rhsKo = rhs.id == "ko"
                if lhsKo != rhsKo { return lhsKo }
                return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            }
    }

    private var hasKoreanPremium: Bool {
        premiumVoices.contains { TTSReaderController.languageCode($0.language) == "ko" }
    }

    var body: some View {
        Section {
            if premiumVoices.isEmpty {
                VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                    Label("설치된 프리미엄 음성이 없어요", systemImage: "arrow.down.circle")
                        .font(.headline)
                    Text("iOS 설정 > 손쉬운 사용 > 말하기 콘텐츠(읽어 주기) > 음성 > 한국어에서 ‘유나(프리미엄)’ 또는 ‘지안(프리미엄)’을 다운로드한 뒤 돌아와 주세요.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 2)
                openSettingsButton("iOS 설정 열기")
                Button {
                    refresh()
                } label: {
                    Label("다운로드 후 목록 새로고침", systemImage: "arrow.clockwise")
                        .frame(minHeight: ReadingSpacing.minTouchTarget)
                }
            } else {
                ForEach(languageGroups) { group in
                    Picker(
                        String(localized: "\(group.title) 음성"),
                        selection: voiceBinding(for: group.id, voices: group.voices)
                    ) {
                        Text("자동 (프리미엄)").tag(String?.none)
                        ForEach(group.voices, id: \.identifier) { voice in
                            Text(verbatim: "\(voice.name) (\(voice.language))").tag(Optional(voice.identifier))
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
                }
                if !hasKoreanPremium {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("한국어 프리미엄 음성이 설치되어 있지 않아요", systemImage: "info.circle")
                            .font(.subheadline.weight(.medium))
                        Text("한국어 책을 낭독하려면 iOS 설정에서 ‘유나(프리미엄)’ 또는 ‘지안(프리미엄)’을 다운로드해 주세요.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 2)
                }
                openSettingsButton("iOS 설정에서 프리미엄 음성 받기")
                Button {
                    refresh()
                } label: {
                    Label("음성 목록 새로고침", systemImage: "arrow.clockwise")
                        .frame(minHeight: ReadingSpacing.minTouchTarget)
                }
            }
        } header: {
            Text("프리미엄 음성")
        } footer: {
            Text("프리미엄 음성만 목록에 표시돼요. iOS 설정 > 손쉬운 사용 > 말하기 콘텐츠(읽어 주기) > 음성에서 다운로드한 뒤 앱으로 돌아오면 자동으로 반영돼요.")
        }
        .onAppear { refresh() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refresh() }
        }
    }

    private func openSettingsButton(_ title: LocalizedStringKey) -> some View {
        Button {
            if let url = URL(string: UIApplication.openSettingsURLString) {
                openURL(url)
            }
        } label: {
            Label(title, systemImage: "gear")
                .frame(minHeight: ReadingSpacing.minTouchTarget)
        }
    }

    private func voiceBinding(for languageCode: String, voices: [AVSpeechSynthesisVoice]) -> Binding<String?> {
        Binding(
            get: {
                guard let stored = selectedVoices[languageCode],
                      voices.contains(where: { $0.identifier == stored }) else { return nil }
                return stored
            },
            set: { next in
                TTSReaderController.setPreferredVoiceID(next, forLanguageCode: languageCode)
                selectedVoices = TTSReaderController.storedPreferredVoices()
            }
        )
    }

    private func refresh() {
        premiumVoices = TTSReaderController.installedPremiumVoices()
        selectedVoices = TTSReaderController.storedPreferredVoices()
    }
}

@MainActor
struct ReaderSpeechPlaybackSection: View {
    @Bindable var store: ViewerSettingsStore
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @State private var upgrade: ProFeature?
    @State private var showsPronunciation = false

    private var pro: ProGate { ProGate(store: proAccess, upgrade: $upgrade) }

    private var effectivePitch: Double {
        pro.isLocked(.advancedTTS) ? 1 : store.value.speech.pitchMultiplier
    }

    private var pitchBinding: Binding<Double> {
        Binding(
            get: { effectivePitch },
            set: { pitch in pro.run(.advancedTTS) { store.value.speech.pitchMultiplier = pitch } }
        )
    }

    var body: some View {
        Section {
            Stepper(
                value: pitchBinding,
                in: ViewerSettings.Speech.pitchMultiplierRange,
                step: 0.1
            ) {
                let pitch = effectivePitch.formatted(.number.precision(.fractionLength(1...2)))
                ProLockedLabel("음성 높이 \(pitch)배", locked: pro.isLocked(.advancedTTS))
                    .monospacedDigit()
            }
            .proUpgradeSheet($upgrade)
            if effectivePitch != 1 {
                Button("기본 높이로 되돌리기") { pitchBinding.wrappedValue = 1 }
            }
            Toggle("낭독 중 손으로 페이지 넘기기", isOn: $store.value.speech.allowManualPageTurn)
        } header: {
            Text("낭독 재생")
        } footer: {
            Text("손으로 페이지를 넘기면 새 페이지의 첫 문장부터 이어 읽어요.")
        }
        Section("괄호 속 내용") {
            Toggle("소괄호 생략 ( ) （ ）", isOn: $store.value.speech.skipParentheses)
            Toggle("대·중괄호 생략 [ ] { }", isOn: $store.value.speech.skipSquareBrackets)
            Toggle("특수 괄호 생략 【 】 《 》 〈 〉", isOn: $store.value.speech.skipCJKBrackets)
            Button {
                showsPronunciation = true
            } label: {
                Label("발음·괄호 규칙 편집", systemImage: "text.quote")
            }
            .badge(store.value.speech.pronunciationRules.filter(\.isEnabled).count)
            .sheet(isPresented: $showsPronunciation) {
                TTSPronunciationSheet(speech: $store.value.speech)
            }
        }
    }
}

@MainActor
struct ReaderAutoScrollAppearanceSection: View {
    @Bindable var store: ViewerSettingsStore

    var body: some View {
        Section("자동 스크롤") {
            Toggle("상하단 부드러운 페이드", isOn: $store.value.autoScroll.edgeFadeEnabled)
        }
    }
}
