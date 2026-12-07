import DesignSystem
import ReaderCore
import SwiftUI

@MainActor
struct ReaderRemoteControllerView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var client = ReaderRemoteClient()
    @State private var pin = ""

    var body: some View {
        Form {
            switch client.phase {
            case .browsing: ReaderRemotePeerList(client: client)
            case .connecting: connecting
            case .needsPIN: pinEntry
            case .needsReconnect: reconnect
            case .connected: ReaderRemotePad(client: client)
            }
            if let message = client.message {
                Section {
                    Text(verbatim: message)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .navigationTitle("리모컨")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { client.updateScene(.init(scenePhase)) }
        .onDisappear { client.stop() }
        .onChange(of: scenePhase) { _, phase in client.updateScene(.init(phase)) }
        .onChange(of: client.phase) { _, phase in
            if phase != .needsPIN { pin = "" }
        }
    }

    private var connecting: some View {
        Section {
            HStack(spacing: ReadingSpacing.item) {
                ProgressView()
                Text("\(client.peer?.name ?? String(localized: "기기"))에 연결하는 중…")
            }
            .frame(minHeight: ReadingSpacing.minTouchTarget)
            Button("취소", role: .cancel) { client.deselect() }
        }
    }

    private var pinEntry: some View {
        Section {
            TextField("PIN 4자리", text: $pin)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                .font(.title2.monospacedDigit())
                .onChange(of: pin) { _, value in
                    let digits = String(value.filter { $0.isASCII && $0.isNumber }.prefix(ReaderRemoteProtocol.pinLength))
                    if digits != value { pin = digits }
                }
                .onSubmit { client.submit(pin: pin) }
            Button("연결") { client.submit(pin: pin) }
                .disabled(pin.count != ReaderRemoteProtocol.pinLength)
            Button("다른 기기 고르기", role: .cancel) { client.deselect() }
        } header: {
            Text(verbatim: client.peer?.name ?? "")
        } footer: {
            Text("상대 기기의 설정 > 하드웨어 입력과 리모컨에서 새 기기 페어링을 시작하고 표시된 PIN을 입력해 주세요. 다음 연결부터는 PIN이 필요 없어요.")
        }
    }

    private var reconnect: some View {
        Section {
            Button("다시 연결") { client.reconnect() }
            Button("새로 페어링") { client.repair() }
            Button("다른 기기 고르기", role: .cancel) { client.deselect() }
        } header: {
            Text(verbatim: client.peer?.name ?? "")
        }
    }
}

@MainActor
private struct ReaderRemotePeerList: View {
    let client: ReaderRemoteClient

    var body: some View {
        Section {
            if client.browseFailed {
                Label("주변 기기를 찾지 못했어요", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
                Button("다시 찾기") { client.startBrowsing() }
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
            } else if client.peers.isEmpty {
                HStack(spacing: ReadingSpacing.item) {
                    ProgressView()
                    Text("주변 기기를 찾는 중…")
                        .foregroundStyle(.secondary)
                }
                .frame(minHeight: ReadingSpacing.minTouchTarget)
            }
            ForEach(client.peers) { peer in
                Button {
                    client.select(peer)
                } label: {
                    Label(peer.name, systemImage: "ipad.and.iphone")
                        .frame(minHeight: ReadingSpacing.minTouchTarget)
                }
                .accessibilityHint("이 기기에 리모컨으로 연결해요.")
            }
        } header: {
            Text("같은 Wi-Fi의 기기")
        } footer: {
            Text("조작할 기기의 설정에서 다른 기기에서 조작 허용을 켜 주세요. 처음 연결할 때는 새 기기 페어링도 시작해 주세요.")
        }
    }
}

@MainActor
private struct ReaderRemotePad: View {
    let client: ReaderRemoteClient

    var body: some View {
        Section {
            statusLine
            Button("연결 끊기", role: .destructive) { client.deselect() }
        } header: {
            Text(verbatim: client.peer?.name ?? "")
        }
        Section {
            Grid(horizontalSpacing: ReadingSpacing.item, verticalSpacing: ReadingSpacing.item) {
                GridRow {
                    padButton(.previousPage)
                    padButton(.nextPage)
                }
                GridRow {
                    padButton(.toggleAutoScroll)
                    padButton(.toggleTTS)
                }
                GridRow {
                    padButton(.addBookmark)
                    padButton(.toggleDimScreen)
                }
            }
            .padding(.vertical, ReadingSpacing.compact)
        } footer: {
            if client.lastOutcome == .unavailable {
                Text("상대 기기에서 지금은 할 수 없는 동작이에요.")
            } else if client.lastOutcome == .noActiveReader {
                Text("상대 기기에 열린 책이 없어요.")
            }
        }
    }

    @ViewBuilder
    private var statusLine: some View {
        if let status = client.status {
            if !status.hasActiveReader {
                LabeledContent("읽는 책", value: String(localized: "열린 책 없음"))
            } else if status.isRedacted {
                LabeledContent("읽는 책", value: String(localized: "비공개 책"))
            } else {
                LabeledContent("읽는 책") {
                    Text(verbatim: status.title ?? "")
                        .lineLimit(2)
                }
                if let progress = status.progress {
                    LabeledContent("위치", value: progress.formatted(.percent.precision(.fractionLength(0))))
                }
            }
        } else {
            LabeledContent("읽는 책", value: String(localized: "확인하는 중…"))
        }
    }

    private func padButton(_ command: ReaderRemoteCommand) -> some View {
        Button {
            client.send(command)
        } label: {
            Label(command.inputTitle, systemImage: command.inputSymbol)
                .labelStyle(.verticalPad)
                .frame(maxWidth: .infinity, minHeight: command.isPageTurn ? 96 : 64)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel(command.inputTitle)
    }
}

private struct VerticalPadLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(spacing: ReadingSpacing.tight) {
            configuration.icon.font(.title2)
            configuration.title.font(.footnote)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private extension LabelStyle where Self == VerticalPadLabelStyle {
    static var verticalPad: VerticalPadLabelStyle { VerticalPadLabelStyle() }
}
