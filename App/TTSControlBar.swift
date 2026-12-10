import AVFoundation
import DesignSystem
import Foundation
import MonetizationKit
import ReaderCore
import SwiftUI
import UIKit

@MainActor
struct TTSControlBar: View {
    @Bindable var reader: TTSReaderController
    let palette: ReaderPalette
    var speech: Binding<ViewerSettings.Speech>? = nil
    var hapticsEnabled = true
    var onOpenPronunciation: (@MainActor () -> Void)? = nil
    @Environment(ViewerSettingsStore.self) private var settings: ViewerSettingsStore?
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @State private var upgrade: ProFeature?
    @State private var showsPremiumGuide = false
    @State private var showsPronunciation = false

    private var pronunciationSettings: Binding<ViewerSettings.Speech>? {
        speech ?? settings.map { store in
            Binding(get: { store.value.speech }, set: { store.value.speech = $0 })
        }
    }

    private func playQuickAction() {
        ReaderHaptics.play(.quickAction, enabled: hapticsEnabled && settings?.value.comfort.hapticsEnabled != false)
    }

    private var pro: ProGate { ProGate(store: proAccess, upgrade: $upgrade, inOpenReader: true) }
    private var pitchPro: ProGate { ProGate(store: proAccess, upgrade: $upgrade) }
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.displayScale) private var displayScale
    @ScaledMetric(relativeTo: .body) private var scaledSpacing = ReadingSpacing.tight

    private var controlSpacing: CGFloat {
        min(scaledSpacing, 12)
    }

    private var hairlineHeight: CGFloat {
        displayScale > 0 ? 1 / displayScale : 0.5
    }

    var body: some View {
        if onOpenPronunciation == nil {
            controls.sheet(isPresented: $showsPronunciation) {
                if let pronunciationSettings { TTSPronunciationSheet(speech: pronunciationSettings) }
            }
        } else {
            controls
        }
    }

    private var controls: some View {
        VStack(spacing: 0) {
            palette.chromeBorder.frame(height: hairlineHeight)
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    stackedLayout
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: controlSpacing) {
                            playbackButtons
                            rateControl
                            playbackOptions
                        }
                        stackedLayout
                    }
                }
            }
            .padding(.horizontal, ReadingSpacing.item)
            .padding(.vertical, ReadingSpacing.tight)
        }
        .foregroundStyle(palette.text)
        .tint(palette.accent)
        .background { palette.chromeBackground }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("읽어 주기 제어")
        .proUpgradeSheet($upgrade)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { reader.refreshVoices() }
        }
        .alert("프리미엄 음성 다운로드", isPresented: $showsPremiumGuide) {
            if let url = URL(string: UIApplication.openSettingsURLString) {
                Button("iOS 설정 열기") { openURL(url) }
            }
            Button("목록 새로고침") { reader.refreshVoices() }
            Button("닫기", role: .cancel) {}
        } message: {
            Text("iOS 설정 > 손쉬운 사용 > 말하기 콘텐츠(읽어 주기) > 음성에서 ‘유나(프리미엄)’ 등 프리미엄 음성을 다운로드한 뒤 돌아와 주세요.")
        }
    }

    private var stackedLayout: some View {
        VStack(spacing: ReadingSpacing.tight) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: controlSpacing) {
                    playbackButtons
                    Spacer(minLength: 0)
                    playbackOptions
                }
                VStack(spacing: ReadingSpacing.tight) {
                    playbackButtons
                    HStack {
                        Spacer(minLength: 0)
                        playbackOptions
                        Spacer(minLength: 0)
                    }
                }
            }
            rateControl
        }
    }

    private var playbackButtons: some View {
        HStack(spacing: 2) {
            control("이전 문단 읽기", icon: "backward.end", action: reader.previousParagraph)
                .disabled(!reader.isActive || reader.isPreparing)
            control(
                reader.isPaused ? "계속 읽기" : "일시 정지",
                icon: reader.isPaused ? "play.fill" : "pause.fill",
                value: reader.isPaused ? String(localized: "일시 정지됨") : (reader.isPreparing ? String(localized: "준비 중") : String(localized: "재생 중")),
                hint: reader.isPaused ? String(localized: "눌러서 읽어 주기를 다시 시작해요.") : String(localized: "눌러서 읽어 주기를 잠시 멈춰요."),
                action: {
                    playQuickAction()
                    reader.toggle()
                }
            )
            control("다음 문단 읽기", icon: "forward.end", action: reader.nextParagraph)
                .disabled(!reader.isActive || reader.isPreparing)
            control(
                "읽어 주기 중지",
                icon: "stop.fill",
                value: nil,
                hint: String(localized: "눌러서 읽어 주기를 멈추고 제어 막대를 닫아요."),
                action: reader.stop
            )
            control(
                "다음 구간 읽기",
                icon: "forward.end.fill",
                value: reader.isPreparing ? String(localized: "준비 중") : nil,
                hint: reader.sleepTimer == .chapterEnd
                    ? String(localized: "현재 장 끝까지 타이머가 켜져 있어 읽어 주기를 중지해요.")
                    : String(localized: "눌러서 다음 구간으로 건너뛰어 읽어요."),
                action: reader.next
            )
            .disabled(reader.isPreparing)
        }
    }

    private var rateControl: some View {
        let multiplier = reader.rate.formatted(.number.precision(.fractionLength(1...2)))
        return Stepper(
            value: Binding(get: { reader.rate }, set: { rate in
                guard rate != reader.rate else { return }
                playQuickAction()
                reader.setRate(rate)
            }),
            in: TTSReaderController.rateRange, step: TTSReaderController.rateStep
        ) {
            Text(verbatim: "\(multiplier)×")
                .font(ReadingTypography.label.monospacedDigit())
                .foregroundStyle(palette.text)
                .fixedSize()
        }
        .frame(minHeight: ReadingSpacing.minTouchTarget)
        .accessibilityLabel("읽는 속도")
        .accessibilityValue("\(multiplier)배")
    }

    private var selectedVoiceLabel: String {
        guard let id = reader.voiceID else { return String(localized: "자동 (프리미엄)") }
        guard let voice = reader.bookVoices.first(where: { $0.identifier == id }) else { return String(localized: "자동 (프리미엄)") }
        return "\(voice.name) (\(voice.language))"
    }

    private var playbackOptions: some View {
        HStack(spacing: ReadingSpacing.compact) {
            voiceMenu
            pitchMenu
            if let deadline = reader.sleepDeadline {
                sleepCountdown(deadline: deadline)
            } else if reader.sleepTimer == .chapterEnd {
                sleepMenu(detail: String(localized: "장 끝"), value: String(localized: "현재 장 끝까지"))
            } else {
                sleepMenu(detail: nil, value: String(localized: "꺼짐"))
            }
        }
    }

    private func sleepCountdown(deadline: ContinuousClock.Instant) -> some View {
        let remaining = ContinuousClock().now.duration(to: deadline).components
        let displayDeadline = Date.now.addingTimeInterval(
            Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
        )
        return TimelineView(SleepCountdownSchedule(deadline: displayDeadline)) { context in
            let seconds = max(0, Int(displayDeadline.timeIntervalSince(context.date).rounded(.up)))
            if seconds > 60 {
                let minutes = (seconds + 59) / 60
                sleepMenu(detail: String(localized: "\(minutes)분"), value: String(localized: "\(minutes)분 남음"))
            } else {
                sleepMenu(
                    detail: "\(seconds / 60):\(String(format: "%02d", seconds % 60))",
                    value: String(localized: "\(seconds / 60)분 \(seconds % 60)초 남음")
                )
            }
        }
    }

    private func sleepMenu(detail: String?, value: String) -> some View {
        Menu {
            Picker("수면 타이머", selection: pro.binding(Binding(
                get: { reader.sleepTimer }, set: { timer in
                    guard timer != reader.sleepTimer else { return }
                    playQuickAction()
                    reader.setSleepTimer(timer)
                }
            ), .advancedTTS) { $0 != .off }) {
                Text("끄기").tag(TTSReaderController.SleepTimer.off)
                ForEach(TTSReaderController.sleepDurations, id: \.self) { minutes in
                    Text("\(minutes)분").tag(TTSReaderController.SleepTimer.minutes(minutes))
                }
                if reader.canSleepAtChapterEnd {
                    Text("현재 장 끝까지").tag(TTSReaderController.SleepTimer.chapterEnd)
                }
            }
        } label: {
            HStack(spacing: ReadingSpacing.compact) {
                Image(systemName: detail == nil ? "moon" : "moon.fill")
                    .font(ReadingTypography.chromeIcon)
                if let detail {
                    Text(detail)
                        .font(ReadingTypography.label.monospacedDigit())
                        .fixedSize()
                }
            }
            .foregroundStyle(palette.accent)
            .frame(minWidth: ReadingSpacing.minTouchTarget, minHeight: ReadingSpacing.minTouchTarget)
            .overlay(alignment: .topTrailing) { proDot(.advancedTTS) }
            .contentShape(Rectangle())
        }
        .accessibilityLabel("수면 타이머")
        .accessibilityValue(value)
    }

    private var voiceMenu: some View {
        Menu {
            if reader.bookVoices.isEmpty && reader.voices.isEmpty {
                Text("설치된 프리미엄 음성이 없어요")
                Button("프리미엄 음성 다운로드 안내", systemImage: "arrow.down.circle") {
                    showsPremiumGuide = true
                }
                Button("음성 목록 새로고침", systemImage: "arrow.clockwise") {
                    reader.refreshVoices()
                }
            } else {
                voicePicker(reader.remembersBookVoice ? "이 책의 프리미엄 음성" : "언어 기본 프리미엄 음성",
                            selection: reader.remembersBookVoice
                                ? pro.binding($reader.voiceID, .advancedTTS) { $0 != nil }
                                : $reader.voiceID,
                            voices: reader.bookVoices)
                if reader.remembersBookVoice {
                    voicePicker("언어 기본 프리미엄 음성", selection: $reader.preferredVoiceID, voices: reader.voices)
                }
                Divider()
                Button("프리미엄 음성 더 받기", systemImage: "arrow.down.circle") {
                    showsPremiumGuide = true
                }
                Button("음성 목록 새로고침", systemImage: "arrow.clockwise") {
                    reader.refreshVoices()
                }
            }
            if onOpenPronunciation != nil || pronunciationSettings != nil {
                Divider()
                Button("발음·괄호 규칙 편집", systemImage: "text.quote") {
                    playQuickAction()
                    if let onOpenPronunciation {
                        onOpenPronunciation()
                    } else {
                        showsPronunciation = true
                    }
                }
            }
        } label: {
            Image(systemName: "person.wave.2")
                .font(ReadingTypography.chromeIcon)
                .imageScale(.medium)
                .foregroundStyle(palette.accent)
                .frame(minWidth: ReadingSpacing.minTouchTarget, minHeight: ReadingSpacing.minTouchTarget)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("읽어 주기 음성")
        .accessibilityValue(selectedVoiceLabel)
        .accessibilityHint("눌러서 읽어 줄 프리미엄 음성을 선택해요.")
    }

    private func voicePicker(
        _ title: LocalizedStringKey, selection: Binding<String?>, voices: [AVSpeechSynthesisVoice]
    ) -> some View {
        let validSelection = Binding<String?>(
            get: {
                guard let id = selection.wrappedValue, voices.contains(where: { $0.identifier == id }) else { return nil }
                return id
            },
            set: { selection.wrappedValue = $0 }
        )
        return Picker(title, selection: validSelection) {
            Text("자동 (프리미엄)").tag(String?.none)
            ForEach(voices, id: \.identifier) { voice in
                Text(verbatim: "\(voice.name) · \(voice.language)").tag(Optional(voice.identifier))
            }
        }
        .pickerStyle(.menu)
    }

    private var pitchMenu: some View {
        let pitch = reader.effectivePitch.formatted(.number.precision(.fractionLength(1...2)))
        return Menu {
            Button("낮추기", systemImage: "minus") {
                pitchPro.run(.advancedTTS) { reader.setPitch(max(0.5, reader.pitch - 0.1)) }
            }
            .disabled(reader.effectivePitch <= 0.5)
            Button("높이기", systemImage: "plus") {
                pitchPro.run(.advancedTTS) { reader.setPitch(min(2, reader.pitch + 0.1)) }
            }
            .disabled(reader.effectivePitch >= 2)
            Button("기본 높이로 되돌리기") {
                pitchPro.run(.advancedTTS) { reader.setPitch(1) }
            }
            .disabled(reader.effectivePitch == 1)
        } label: {
            Image(systemName: "waveform")
                .font(ReadingTypography.chromeIcon)
                .foregroundStyle(palette.accent)
                .frame(minWidth: ReadingSpacing.minTouchTarget, minHeight: ReadingSpacing.minTouchTarget)
                .overlay(alignment: .topTrailing) {
                    if pitchPro.isLocked(.advancedTTS) { proDotBadge }
                }
                .contentShape(Rectangle())
        }
        .accessibilityLabel("음성 높이")
        .accessibilityValue("\(pitch)배")
    }

    @ViewBuilder
    private func proDot(_ feature: ProFeature) -> some View {
        if pro.isLocked(feature) {
            proDotBadge
        }
    }

    private var proDotBadge: some View {
        ProBadge()
            .scaleEffect(0.75, anchor: .topTrailing)
            .allowsHitTesting(false)
    }

    private func control(
        _ title: LocalizedStringKey,
        icon: String,
        value: String? = nil,
        hint: String = "",
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .frame(minWidth: ReadingSpacing.minTouchTarget, minHeight: ReadingSpacing.minTouchTarget)
        }
        .buttonStyle(ReaderHUDIconButtonStyle(palette: palette))
        .foregroundStyle(palette.accent)
        .accessibilityLabel(Text(title))
        .accessibilityValue(value ?? "")
        .accessibilityHint(hint)
    }
}

private struct SleepCountdownSchedule: TimelineSchedule {
    let deadline: Date

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> [Date] {
        var dates = [startDate]
        let remaining = deadline.timeIntervalSince(startDate)
        guard remaining > 0 else { return dates }
        var tick = remaining > 60 ? (ceil(remaining / 60) - 1) * 60 : ceil(remaining) - 1
        while tick >= 0 {
            dates.append(deadline.addingTimeInterval(-tick))
            tick -= tick > 60 ? 60 : 1
        }
        return dates
    }
}

extension View {
    @MainActor
    func ttsDimOverlay(active: Bool) -> some View {
        overlay {
            if active {
                Color.black.opacity(0.5)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}
