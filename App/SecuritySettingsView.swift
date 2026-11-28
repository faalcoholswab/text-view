import SwiftUI

@MainActor
struct SecuritySettingsView: View {
    @Environment(PrivacyLockManager.self) private var privacyLock: PrivacyLockManager?
    @AppStorage("remote.allowsExternalCovers") private var allowsExternalCovers = false

    var body: some View {
        Form {
            Section {
                NavigationLink {
                    PrivacyLockSettingsView()
                } label: {
                    LabeledContent("앱 잠금") {
                        let status: LocalizedStringKey = privacyLock?.isEnabled == true ? "켬" : "끔"
                        Text(status)
                    }
                }
                .accessibilityHint("앱을 열 때 인증을 요구하도록 설정할 수 있어요.")
            }
            Section {
                Toggle("OPDS 외부 표지 허용", isOn: $allowsExternalCovers)
            } footer: {
                Text("모든 OPDS 서버에 적용돼요. 켜면 표지 이미지를 제공하는 다른 서버가 이 기기의 IP 주소와 요청한 이미지를 알 수 있어요.")
            }
        }
        .navigationTitle("보안 및 개인정보")
        .navigationBarTitleDisplayMode(.inline)
    }
}
