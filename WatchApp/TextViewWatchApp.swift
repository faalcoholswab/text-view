import SwiftUI
#if canImport(ReaderCore)
import ReaderCore
#endif

@main
struct TextViewWatchApp: App {
    var body: some Scene {
        WindowGroup { WatchReaderView() }
    }
}

@MainActor
private struct WatchReaderView: View {
    @State private var client = WatchReaderClient()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                progress
                HStack(spacing: 8) {
                    iconButton(.previousPage, "이전 페이지", symbol: "chevron.left")
                    iconButton(.nextPage, "다음 페이지", symbol: "chevron.right")
                }
                HStack(spacing: 8) {
                    if client.snapshot.isSpeaking {
                        iconButton(.pauseTTS, "읽어 주기 일시 정지", symbol: "pause.fill")
                    } else {
                        iconButton(.playTTS, "읽어 주기 시작", symbol: "play.fill")
                    }
                    iconButton(.addBookmark, "책갈피 추가", symbol: "bookmark")
                }
                Button("진행률 새로 고침") { client.send(.requestProgress) }
                    .frame(minHeight: 44)
                    .disabled(!client.isReachable || client.isSending)
                if let feedback = client.feedback {
                    Text(feedback).font(.footnote)
                } else if !client.isReachable {
                    Text("iPhone에서 Text View를 열어 주세요.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 4)
        }
        .navigationTitle("Text View")
        .task { client.start() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { client.send(.requestProgress) }
        }
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(client.snapshot.title ?? "열린 책이 없어요")
                .font(.headline).lineLimit(2)
            if let fraction = client.snapshot.progress {
                ProgressView(value: fraction) {
                    Text(fraction, format: .percent.precision(.fractionLength(0)))
                }
                .accessibilityLabel("독서 진행률")
                .accessibilityValue(Text(fraction, format: .percent.precision(.fractionLength(0))))
            }
        }
    }

    private func iconButton(_ command: WatchCommand, _ label: LocalizedStringKey, symbol: String) -> some View {
        Button { client.send(command) } label: {
            Image(systemName: symbol)
                .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
        }
        .accessibilityLabel(Text(label))
        .disabled(!client.isReachable || client.isSending || !client.snapshot.hasActiveReader)
    }
}
