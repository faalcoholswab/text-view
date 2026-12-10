import CoreText
import DesignSystem
import PDFKit
import ReaderCore
import SwiftUI
import UIKit

@MainActor
struct PDFOCRReflowSheet: View {
    let model: PDFViewerViewModel
    let settings: ViewerSettingsStore
    let library: LibrarySession

    @Environment(\.openURL) private var openURL
    @State private var speech = TTSReaderController()
    @State private var result: Result?
    @State private var retry = 0
    @State private var language = PDFOCRLanguage.koreanEnglishJapanese
    @State private var speechError: String?

    private var isMissingPremiumVoiceAlert: Bool {
        guard let speechError, let premiumNotice = speech.missingPremiumVoiceNotice else { return false }
        return speechError == premiumNotice
    }

    private struct Work: Equatable, Sendable {
        let page: PDFOCRPage?
        let level: PDFOCRRecognitionLevel
        let critical: Bool
        let language: PDFOCRLanguage
        let retry: Int
    }

    private enum Output {
        case text(String), failed, unsupportedLanguage, deferredForHeat
    }

    private struct Result {
        let work: Work
        let output: Output
    }

    private var page: PDFOCRPage? {
        let book = model.selection.book
        guard model.canNavigate, library.canPresent(book), let url = model.document?.documentURL else { return nil }
        return PDFOCRPage(
            bookID: book.id, url: url, index: model.currentPage, lease: model.selection.fileAccess,
            persistsText: !book.isSecretVault && model.document?.allowsCopying == true
        )
    }

    @ViewBuilder
    var body: some View {
        let palette = settings.value.palette
        let work = Work(
            page: page, level: ReaderPowerPolicy.shared.reduced ? .fast : .accurate,
            critical: ReaderPowerPolicy.shared.critical,
            language: language, retry: retry
        )
        content(work, palette: palette)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(palette.text)
            .background(palette.background.ignoresSafeArea())
            .tint(palette.accent)
            .environment(\.colorScheme, palette.isDark ? .dark : .light)
            .navigationTitle("OCR 리플로우")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(palette.chromeBackground, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(palette.isDark ? .dark : .light, for: .navigationBar)
            .toolbar {
                if work.page != nil {
                    ToolbarItem(placement: .topBarTrailing) { self.actions(work, palette: palette) }
                }
            }
            .task(id: work) { await self.load(work) }
            .onChange(of: work.page) { _, _ in self.stopSpeech() }
            .onChange(of: work.language) { _, _ in self.stopSpeech() }
            .onDisappear { self.stopSpeech() }
            .alert(
                isMissingPremiumVoiceAlert ? LocalizedStringKey("프리미엄 음성 필요") : LocalizedStringKey("읽어 주기"),
                isPresented: Binding(
                get: { self.speechError != nil },
                set: {
                    if !$0 {
                        self.speechError = nil
                        self.speech.clearMissingPremiumVoiceNotice()
                    }
                }
            )) {
                if isMissingPremiumVoiceAlert,
                   let url = URL(string: UIApplication.openSettingsURLString) {
                    Button("iOS 설정 열기") {
                        speech.clearMissingPremiumVoiceNotice()
                        openURL(url)
                    }
                }
                Button("확인", role: .cancel) {
                    speech.clearMissingPremiumVoiceNotice()
                }
            } message: {
                Text(self.speechError ?? "")
            }
    }

    @ViewBuilder
    private func content(_ work: Work, palette: ReaderPalette) -> some View {
        if let page = work.page {
            switch output(for: work) {
            case let .text(text)? where !text.isEmpty:
                PDFOCRReflowText(
                    pageIndex: page.index, text: text, typography: settings.value.text,
                    allowsTextSelection: !model.selection.book.isSecretVault && model.document?.allowsCopying == true
                )
                .id(page.index)
            case .text?:
                ContentUnavailableView("인식된 글자가 없어요", systemImage: "text.viewfinder",
                                       description: Text("스캔이 흐리거나 지원되지 않는 언어일 수 있어요."))
            case .unsupportedLanguage?:
                ContentUnavailableView(
                    "이 언어를 인식할 수 없어요", systemImage: "character.bubble",
                    description: Text("현재 인식 모드에서 지원하지 않는 언어예요. OCR 옵션에서 언어를 바꿔 보세요.")
                )
            case .deferredForHeat?:
                ContentUnavailableView {
                    Label {
                        Text(String(localized: "기기가 식을 때까지 글자 인식을 쉬어요."))
                    } icon: {
                        Image(systemName: "thermometer.high")
                    }
                }
            case .failed?:
                ContentUnavailableView {
                    Label("이 쪽을 인식하지 못했어요", systemImage: "exclamationmark.circle")
                } actions: {
                    Button {
                        self.retry += 1
                    } label: {
                        Text("다시 시도")
                            .frame(minWidth: ReadingSpacing.minTouchTarget, minHeight: ReadingSpacing.minTouchTarget)
                    }
                    .buttonStyle(.bordered)
                }
            case nil:
                ProgressView("스캔에서 글자를 읽는 중이에요…")
                    .tint(palette.accent)
            }
        } else {
            ContentUnavailableView("현재 쪽을 열 수 없어요", systemImage: "doc")
        }
    }

    private func actions(_ work: Work, palette: ReaderPalette) -> some View {
        Menu {
            Menu("인식 언어") {
                Picker("인식 언어", selection: self.$language) {
                    Text("한국어 · 영어 · 일본어").tag(PDFOCRLanguage.koreanEnglishJapanese)
                    Text("중국어 간체").tag(PDFOCRLanguage.simplifiedChinese)
                    Text("중국어 번체").tag(PDFOCRLanguage.traditionalChinese)
                }
            }
            if case let .text(text)? = self.output(for: work), !text.isEmpty {
                self.textActions(text)
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .frame(minWidth: ReadingSpacing.minTouchTarget, minHeight: ReadingSpacing.minTouchTarget)
                .contentShape(Rectangle())
        }
        .tint(palette.accent)
        .accessibilityLabel("OCR 옵션")
    }

    @ViewBuilder
    private func textActions(_ text: String) -> some View {
        if model.document?.allowsCopying == true {
            Button {
                guard model.document?.allowsCopying == true else { return }
                ReaderClipboard.copyLocal(text, expiringAfter: model.selection.book.isSecretVault ? 60 : nil)
                UIAccessibility.post(notification: .announcement, argument: String(localized: "본문을 복사했어요."))
            } label: {
                Label("본문 복사", systemImage: "doc.on.doc")
            }
        }
        if self.speech.isActive {
            Button {
                self.speech.toggle()
            } label: {
                Label(self.speech.isPaused ? "계속 읽기" : "일시 정지",
                      systemImage: self.speech.isPaused ? "play" : "pause")
            }
            Button {
                self.stopSpeech()
            } label: {
                Label("읽어 주기 중지", systemImage: "stop")
            }
        } else {
            Button {
                self.startSpeech(text)
            } label: {
                Label("읽어 주기", systemImage: "speaker.wave.2")
            }
        }
    }

    private func output(for work: Work) -> Output? {
        guard let result, result.work.page == work.page, result.work.language == work.language,
              result.work.retry == work.retry else { return nil }
        if case let .text(text) = result.output, !text.isEmpty { return result.output }
        return result.work == work ? result.output : nil
    }

    private func load(_ work: Work) async {
        guard let page = work.page, output(for: work) == nil, !Task.isCancelled else { return }
        let output: Output
        do {
            let text = try await PDFOCRReflowService.shared.text(for: page, level: work.level, language: work.language)
            output = .text(text)
        } catch PDFOCRReflowService.RecognitionError.unsupportedLanguages {
            output = .unsupportedLanguage
        } catch PDFOCRReflowService.RecognitionError.deferredForHeat {
            output = .deferredForHeat
        } catch {
            output = .failed
        }
        guard !Task.isCancelled, self.page == page, language == work.language, retry == work.retry else { return }
        result = Result(work: work, output: output)
    }

    private func startSpeech(_ text: String) {
        let book = model.selection.book
        speech.useSettings(settings)
        speech.useBook(book, library: library)
        var delivered = false
        let title = String(localized: "\(model.currentPage + 1)쪽")
        speech.start(title: book.title, isPrivate: book.isSecretVault, provider: {
            guard !delivered else { return nil }
            delivered = true
            return TTSReaderSegment(title: title, text: text)
        }, onError: { self.speechError = $0 })
    }

    private func stopSpeech() {
        speech.stop()
        speech.clearMissingPremiumVoiceNotice()
        speechError = nil
    }
}

@MainActor
private struct PDFOCRReflowText: View {
    let pageIndex: Int
    let text: String
    let typography: ViewerSettings.Text
    let allowsTextSelection: Bool
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1

    @ViewBuilder
    var body: some View {
        let font = ReaderFont.resolvedUIFont(for: typography, size: CGFloat(typography.fontSize) * scale)
        ScrollView {
            VStack(alignment: .leading, spacing: ReadingSpacing.item) {
                Text("\(self.pageIndex + 1)쪽")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                let recognized = Text(verbatim: self.text)
                    .font(Font(font as CTFont))
                    .lineSpacing(max(0, font.lineHeight * (CGFloat(self.typography.lineHeightMultiple) - 1)))
                    .tracking(font.pointSize * CGFloat(self.typography.letterSpacing))
                    .fixedSize(horizontal: false, vertical: true)
                if allowsTextSelection {
                    recognized.textSelection(.enabled)
                } else {
                    recognized
                }
            }
            .frame(maxWidth: 680, alignment: .leading)
            .padding(.horizontal, ReadingSpacing.gutter)
            .padding(.vertical, ReadingSpacing.item)
            .frame(maxWidth: .infinity)
        }
    }
}
