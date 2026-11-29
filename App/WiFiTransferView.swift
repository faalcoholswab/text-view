import DesignSystem
import MonetizationKit
import SwiftUI
import UIKit

@MainActor
struct WiFiTransferView: View {
    let model: WiFiTransferViewModel
    /// Onboarding passes false: the first-launch guide never leads into an upgrade sheet.
    var offersProUpsell = true

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @ScaledMetric(relativeTo: .body) private var scaledTightSpacing = ReadingSpacing.tight
    @State private var copiedAddress: String?
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @State private var upgrade: ProFeature?

    /// Uploading (address + PIN) is free; the QR connection is part of Pro's Wi-Fi download.
    private var pro: ProGate { ProGate(store: proAccess, upgrade: $upgrade) }

    private var rowSpacing: CGFloat {
        min(scaledTightSpacing, 12)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label {
                        Text("전송은 암호화되지 않아요. 집·회사처럼 믿을 수 있는 Wi-Fi에서만 켜고, 공용 Wi-Fi에서는 사용하지 마세요.")
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .accessibilityHidden(true)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("보안 안내. 전송은 암호화되지 않아요. 집·회사처럼 믿을 수 있는 Wi-Fi에서만 켜고, 공용 Wi-Fi에서는 사용하지 마세요.")

                    Toggle("Wi-Fi 파일 전송", isOn: Binding(
                        get: { model.isRunning },
                        set: { enabled in
                            if enabled && scenePhase == .active { model.start() }
                            else { model.stop() }
                        }
                    ))
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
                    .disabled(scenePhase != .active)
                    .accessibilityHint(
                        scenePhase == .active
                            ? (model.isRunning
                                ? "눌러서 Wi-Fi 전송을 중지해요."
                                : "눌러서 같은 Wi-Fi의 기기와 파일을 주고받을 수 있게 열어요.")
                            : "앱이 활성 상태일 때만 켤 수 있어요."
                    )

                    if let error = model.error {
                        Label {
                            Text(error)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.circle.fill")
                                .foregroundStyle(.red)
                                .accessibilityHidden(true)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("전송 오류: \(error)")
                    } else {
                        Text(model.status)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel("전송 상태")
                            .accessibilityValue("\(model.isRunning ? "전송 켜짐" : "전송 꺼짐"), \(model.status)")
                    }
                } footer: {
                    Text("다른 앱으로 전환하거나 이 화면을 닫으면 Wi-Fi 전송이 자동으로 중지돼요.")
                }

                if let address = model.address {
                    connectionSection(address)
                }

                Section("전송 기록") {
                    if model.history.isEmpty {
                        Text("아직 받은 파일이 없어요.")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        ForEach(model.history) { entry in
                            historyRow(entry)
                        }
                    }
                }
            }
            .navigationTitle("Wi-Fi 전송")
            .navigationBarTitleDisplayMode(.inline)
            .proUpgradeSheet($upgrade)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("닫기") {
                        model.stop()
                        dismiss()
                    }
                    .accessibilityHint(
                        model.isRunning ? "Wi-Fi 전송을 중지하고 이 화면을 닫아요." : "이 화면을 닫아요."
                    )
                }
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase != .active { model.stop() }
        }
        .onChange(of: model.address) { previous, current in
            copiedAddress = nil
            if previous == nil, current != nil {
                UIAccessibility.post(
                    notification: .announcement,
                    argument: String(localized: "Wi-Fi 전송이 켜졌어요. 연결 주소와 일회용 PIN을 확인해 주세요.")
                )
            }
        }
        .onDisappear { model.stop() }
    }

    private func connectionSection(_ address: String) -> some View {
        Section {
            if let qr = model.connectionQR {
                if pro.allows(.wifiDownload) {
                    Image(uiImage: qr)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 140, height: 140)
                        .padding(24) // Keep the white quiet zone in both appearances.
                        .background(.white)
                        .frame(maxWidth: .infinity)
                        .accessibilityLabel("연결 주소 QR 코드")
                } else if offersProUpsell {
                    Button {
                        pro.present(.wifiDownload)
                    } label: {
                        ProLockedLabel("QR 코드로 연결", systemImage: "qrcode", locked: true)
                            .frame(minHeight: ReadingSpacing.minTouchTarget)
                    }
                    .accessibilityHint("QR 코드 연결은 Pro 기능이에요. 주소와 PIN으로는 지금 바로 연결할 수 있어요.")
                }
            }
            credential(address, name: String(localized: "연결 주소"), spokenValue: address, font: .title3)
            Button {
                UIPasteboard.general.string = address
                copiedAddress = address
                UIAccessibility.post(notification: .announcement, argument: String(localized: "연결 주소를 복사했어요."))
            } label: {
                Label(copiedAddress == address ? "주소를 복사했어요" : "주소 복사",
                      systemImage: copiedAddress == address ? "checkmark" : "doc.on.doc")
            }
            .frame(minHeight: ReadingSpacing.minTouchTarget)
            .accessibilityHint("연결 주소를 클립보드에 복사해요.")

            if let pin = model.pin {
                credential(pin, name: String(localized: "일회용 PIN"), spokenValue: pin.map { String($0) }.joined(separator: " "), font: .largeTitle)
            } else if model.canReissuePIN {
                Button("새 PIN 받기") { model.reissuePIN() }
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
                    .accessibilityHint("연결된 기기는 그대로 두고 새 일회용 PIN을 만들어요.")
            } else {
                Text("새 PIN을 받으려면 Wi-Fi 전송을 껐다가 다시 켜 주세요.")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("연결 정보")
        } footer: {
            Text("같은 Wi-Fi의 기기에서 QR 코드를 스캔하거나 주소를 열고 일회용 PIN을 입력해 주세요. 로그인할 때마다 PIN이 바뀌어요.")
        }
    }

    private func credential(_ value: String, name: String, spokenValue: String, font: Font) -> some View {
        VStack(alignment: .leading, spacing: rowSpacing) {
            Text(name)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
            Text(verbatim: value)
                .font(font.monospaced().weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .accessibilityLabel(Text(name))
                .accessibilityValue(Text(verbatim: spokenValue))
                .accessibilityHint("길게 눌러서 복사할 수 있어요.")
        }
    }

    private func historyRow(_ entry: WiFiTransferViewModel.HistoryEntry) -> some View {
        VStack(alignment: .leading, spacing: rowSpacing) {
            Text(verbatim: entry.filename)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: entry.byteCount), countStyle: .file))
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(entry.date, format: .dateTime.month().day().hour().minute().second())
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Label {
                Text(entry.message)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: entry.succeeded ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .foregroundStyle(entry.succeeded ? .green : .red)
                    .accessibilityHidden(true)
            }
            .accessibilityLabel(entry.succeeded ? "전송 성공: \(entry.message)" : "전송 실패: \(entry.message)")
        }
        .accessibilityElement(children: .combine)
    }
}
