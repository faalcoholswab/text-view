import DesignSystem
import Foundation
import Observation
import ReaderCore
import SwiftUI
import TextEngine

@MainActor
struct RSVPReaderOverlay: View {
    let text: String
    let startingUTF16Offset: Int
    let palette: ReaderPalette
    @Binding var settings: ViewerSettings.RSVP
    let onExit: (Int) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @ScaledMetric(relativeTo: .largeTitle) private var pivotSize = 42.0
    @State private var playback = RSVPPlayback()
    @State private var didReportExit = false

    init(
        text: String, startingUTF16Offset: Int = 0, palette: ReaderPalette,
        settings: Binding<ViewerSettings.RSVP>, onExit: @escaping (Int) -> Void
    ) {
        self.text = text
        self.startingUTF16Offset = startingUTF16Offset
        self.palette = palette
        _settings = settings
        self.onExit = onExit
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: ReadingSpacing.item) {
                    header
                    Spacer(minLength: 0)
                    readingWindow
                    Spacer(minLength: 0)
                    controls.frame(maxWidth: 450)
                }
                .padding(.horizontal, ReadingSpacing.gutter)
                .padding(.vertical, ReadingSpacing.item)
                .frame(minHeight: geometry.size.height)
                .frame(maxWidth: .infinity)
            }
        }
        .background(palette.background.ignoresSafeArea())
        .foregroundStyle(palette.text)
        .tint(palette.accent)
        .environment(\.colorScheme, palette.isDark ? .dark : .light)
        .transaction { $0.disablesAnimations = true; $0.animation = nil }
        .task(id: settings.chunkSize) {
            await playback.rebuild(text: text, from: startingUTF16Offset, chunkSize: settings.chunkSize)
        }
        .onChange(of: settings.wordsPerMinute, initial: true) { _, wpm in playback.setWPM(wpm) }
        .onChange(of: reduceMotion) { _, reduced in if reduced { playback.pause() } }
        // Only a critically hot device stops the words; otherwise the reader's pace is kept.
        .onChange(of: ReaderPowerPolicy.shared.critical, initial: true) { _, critical in
            if critical { playback.pause() }
        }
        .onChange(of: scenePhase) { _, phase in if phase != .active { playback.pause() } }
        .onDisappear { reportExit() }
        .accessibilityAction(.escape) { close() }
    }

    private var header: some View {
        HStack {
            Text("빠르게 읽기")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button(action: close) { Image(systemName: "xmark") }
                .buttonStyle(ReaderHUDIconButtonStyle(palette: palette))
                .accessibilityLabel("빠르게 읽기 닫기")
                .keyboardShortcut(.cancelAction)
        }
    }

    @ViewBuilder
    private var readingWindow: some View {
        Group {
            if playback.isLoading {
                ProgressView("단어 준비 중…")
            } else if let token = playback.token {
                RSVPWordFocus(token: token, fontSize: pivotSize, palette: palette)
            } else if playback.isAtEnd {
                Text("이 구간을 다 읽었어요.")
            } else {
                Text("이 구간에는 읽을 단어가 없어요.")
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: max(76, pivotSize * 1.75))
    }

    private var controls: some View {
        VStack(spacing: ReadingSpacing.compact) {
            ProgressView(value: Double(playback.wordsRead), total: Double(max(1, playback.wordCount))) {
                Text("읽기 진행률")
            } currentValueLabel: {
                Text("\(playback.wordsRead) / \(playback.wordCount)")
                    .font(ReadingTypography.label.monospacedDigit())
            }
            .padding(.bottom, ReadingSpacing.compact)

            Stepper(value: $settings.wordsPerMinute, in: ViewerSettings.RSVP.wordsPerMinuteRange, step: 25) {
                Text("분당 \(settings.wordsPerMinute)단어")
                    .monospacedDigit()
            }
            .frame(minHeight: ReadingSpacing.minTouchTarget)
            Stepper(value: $settings.chunkSize, in: ViewerSettings.RSVP.chunkSizeRange) {
                Text("한 번에 \(settings.chunkSize)단어")
                    .monospacedDigit()
            }
            .frame(minHeight: ReadingSpacing.minTouchTarget)

            HStack(spacing: ReadingSpacing.item) {
                Button(action: playback.rewind) { Image(systemName: "gobackward.10") }
                    .buttonStyle(ReaderHUDIconButtonStyle(palette: palette))
                    .accessibilityLabel("10단어 뒤로")
                    .disabled(playback.isLoading || playback.wordsRead == 0)
                Button(action: playback.toggle) {
                    Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                }
                .buttonStyle(ReaderHUDIconButtonStyle(palette: palette))
                .accessibilityLabel(playbackLabel)
                .disabled(playback.isLoading || playback.wordCount == 0 || ReaderPowerPolicy.shared.critical)
                .keyboardShortcut(.space, modifiers: [])
            }
            if ReaderPowerPolicy.shared.critical {
                Text("기기가 많이 뜨거워 빠르게 읽기를 잠시 멈췄어요.")
                    .font(ReadingTypography.label)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var playbackLabel: String {
        if playback.isPlaying { return String(localized: "빠르게 읽기 일시 정지") }
        return playback.isAtEnd ? String(localized: "처음부터 다시 읽기") : String(localized: "빠르게 읽기 재생")
    }

    private func close() {
        reportExit()
        dismiss()
    }

    private func reportExit() {
        guard !didReportExit else { return }
        didReportExit = true
        playback.pause()
        onExit(playback.exitOffset ?? min(max(0, startingUTF16Offset), text.utf16.count))
    }
}

@MainActor
private struct RSVPWordFocus: View {
    let token: RSVPWordStream.Token
    let fontSize: CGFloat
    let palette: ReaderPalette

    var body: some View {
        let text = token.text
        let pivot = text.index(text.startIndex, offsetBy: token.orpIndex)
        let prefix = String(text[..<pivot])
        let suffix = String(text[text.index(after: pivot)...])
        let letter = String(text[pivot])
        let font = Font.system(size: fontSize, weight: .medium)
        return Canvas { context, size in
            let left = context.resolve(Text(verbatim: prefix).font(font).foregroundColor(palette.text))
            let focal = context.resolve(Text(verbatim: letter).font(font).foregroundColor(palette.accent).underline())
            let right = context.resolve(Text(verbatim: suffix).font(font).foregroundColor(palette.text))
            let proposal = CGSize(width: 100_000, height: 1_000)
            let halfFocal = focal.measure(in: proposal).width / 2
            let widestSide = max(left.measure(in: proposal).width, right.measure(in: proposal).width) + halfFocal
            let fit = min(1, (size.width / 2) / max(1, widestSide))
            var drawing = context
            drawing.translateBy(x: size.width / 2, y: size.height / 2)
            drawing.scaleBy(x: fit, y: fit)
            drawing.draw(left, at: CGPoint(x: -halfFocal, y: 0), anchor: .trailing)
            drawing.draw(focal, at: .zero, anchor: .center)
            drawing.draw(right, at: CGPoint(x: halfFocal, y: 0), anchor: .leading)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: text))
    }
}

@MainActor
@Observable
private final class RSVPPlayback {
    private var stream: RSVPWordStream?
    private var index = 0
    private var textLength = 0
    private var anchorOverride: Int?
    private(set) var isLoading = true
    private(set) var isPlaying = false

    @ObservationIgnored private let clock = ContinuousClock()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var deadline: ContinuousClock.Instant?
    @ObservationIgnored private var interval = Duration.zero
    @ObservationIgnored private var remaining = 1.0
    @ObservationIgnored private var wpm = ViewerSettings.RSVP.defaultWordsPerMinute
    /// A baseline pace keeps live WPM changes O(1), with punctuation and length weights intact.
    private nonisolated static let baseWPM = ViewerSettings.RSVP.wordsPerMinuteRange.lowerBound

    deinit { task?.cancel() }

    var token: RSVPWordStream.Token? {
        guard let stream, stream.tokens.indices.contains(index) else { return nil }
        return stream.tokens[index]
    }
    var wordCount: Int { stream?.wordCount ?? 0 }
    var wordsRead: Int { token?.wordRange.lowerBound ?? wordCount }
    var isAtEnd: Bool { wordCount > 0 && token == nil }
    var exitOffset: Int? { anchorOverride ?? token?.sourceRange.lowerBound ?? (isAtEnd ? textLength : nil) }

    func rebuild(text: String, from initialOffset: Int, chunkSize: Int) async {
        let offset = exitOffset ?? initialOffset
        pause()
        isLoading = true
        // A newer chunk size cancels this scan, which then stops at its next checkpoint rather
        // than tokenizing the rest of a long chapter alongside the new one.
        let work = Task.detached(priority: .userInitiated) {
            try RSVPWordStream(text: text, wordsPerMinute: Self.baseWPM, wordsPerChunk: chunkSize) {
                try Task.checkCancellation()
            }
        }
        let built = await withTaskCancellationHandler { try? await work.value } onCancel: { work.cancel() }
        guard !Task.isCancelled, let next = built else { return }
        textLength = text.utf16.count
        let anchor = min(max(0, offset), textLength)
        stream = next
        index = next.tokenIndex(containingUTF16Offset: anchor) ?? Self.firstToken(after: anchor, in: next)
        // Changing chunk size must not move the saved source position before playback resumes.
        anchorOverride = anchor
        remaining = 1
        isLoading = false
    }

    private static func firstToken(after offset: Int, in stream: RSVPWordStream) -> Int {
        var low = 0
        var high = stream.tokens.count
        while low < high {
            let middle = low + (high - low) / 2
            if stream.tokens[middle].sourceRange.lowerBound < offset { low = middle + 1 }
            else { high = middle }
        }
        return low
    }

    func toggle() {
        if isPlaying { pause(); return }
        guard !isLoading, wordCount > 0, !ReaderPowerPolicy.shared.critical else { return }
        if isAtEnd { index = 0; remaining = 1 }
        anchorOverride = nil
        play()
    }

    func pause() {
        if let deadline, interval > .zero {
            remaining = min(1, max(0, clock.now.duration(to: deadline) / interval))
        }
        task?.cancel()
        task = nil
        deadline = nil
        isPlaying = false
    }

    func setWPM(_ value: Int) {
        guard value != wpm else { return }
        let wasPlaying = isPlaying
        if wasPlaying { pause() }
        wpm = value
        if wasPlaying { play() }
    }

    func rewind() {
        guard !isLoading, let stream, let target = stream.tokenIndex(rewindingWords: 10, from: index) else { return }
        let wasPlaying = isPlaying
        pause()
        index = target
        anchorOverride = nil
        remaining = 1
        if wasPlaying { play() }
    }

    private func duration(of token: RSVPWordStream.Token) -> Duration {
        let milliseconds = Double(token.durationMilliseconds) * Double(Self.baseWPM) / Double(wpm)
        return .seconds(milliseconds / 1_000)
    }

    private func play() {
        guard let token else { return }
        interval = duration(of: token)
        let start = clock.now.advanced(by: interval * remaining)
        deadline = start
        isPlaying = true
        let clock = self.clock
        task = Task { [weak self] in
            var readyAt = start
            while !Task.isCancelled {
                do { try await clock.sleep(until: readyAt) } catch { return }
                guard let self, !Task.isCancelled, let next = advance(after: readyAt) else { return }
                readyAt = next
            }
        }
    }

    private func advance(after previousDeadline: ContinuousClock.Instant) -> ContinuousClock.Instant? {
        index += 1
        remaining = 1
        guard let token else {
            deadline = nil
            isPlaying = false
            task = nil
            return nil
        }
        interval = duration(of: token)
        let next = previousDeadline.advanced(by: interval)
        let now = clock.now
        // Preserve cadence under normal jitter, but don't skip a word after a long stall.
        let readyAt = next > now ? next : now.advanced(by: interval)
        deadline = readyAt
        return readyAt
    }
}
