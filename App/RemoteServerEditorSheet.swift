import DesignSystem
import Foundation
import MonetizationKit
import ReaderCore
import RemoteKit
import SwiftUI
import UIKit

@MainActor
struct RemoteServerEditorSheet: View {
    let servers: RemoteServerStore
    let editing: RemoteServer?
    var onSaved: ((RemoteServer) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var name: String
    @State private var kind: RemoteServer.Kind
    @State private var address: String
    @StateObject private var smbBrowser = SMBBonjourBrowser()
    @State private var username = ""
    @State private var password = ""
    @State private var kavitaUsesAPIKey = false
    @State private var kavitaAPIKey = ""
    @State private var plaintextConsentEndpoint: EndpointSignature?
    @State private var credentialState: CredentialState
    @State private var credentialRetryToken = 0
    @State private var inheritedOrigin: EndpointOrigin?
    @State private var originChangedNotice: String?
    @State private var validationError: String?
    @State private var saveError: String?
    @State private var isSaving = false
    @State private var testState: ConnectionTestState = .idle
    @State private var testToken = UUID()
    @State private var testTask: Task<Void, Never>?
    @Environment(ProAccessStore.self) private var proAccess: ProAccessStore?
    @State private var upgrade: ProFeature?

    private var pro: ProGate { ProGate(store: proAccess, upgrade: $upgrade) }

    /// Free: one WebDAV or OPDS server. An existing server keeps working whatever its kind.
    private func serverDecision(for proposed: RemoteServer.Kind) -> GateDecision {
        let isPro = pro.allows(.unlimitedRemoteServers)
        if let editing {
            return ProPolicy.editServerDecision(from: editing.kind.proCategory, to: proposed.proCategory, isPro: isPro)
        }
        let others = servers.servers.map(\.kind.proCategory)
        return ProPolicy.addServerDecision(proposed.proCategory, existing: others, isPro: isPro)
    }

    private var kindSelection: Binding<RemoteServer.Kind> {
        Binding(
            get: { kind },
            set: { proposed in
                if proposed != kind, let feature = serverDecision(for: proposed).requiredFeature {
                    pro.present(feature)
                } else {
                    kind = proposed
                }
            }
        )
    }

    private struct EndpointOrigin: Equatable {
        let scheme: String
        let host: String
        let port: Int?

        init?(url: URL) {
            guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let scheme = parts.scheme?.lowercased(),
                  let host = parts.host?.lowercased(), !host.isEmpty else {
                return nil
            }
            self.scheme = scheme
            self.host = host
            self.port = parts.port ?? Self.defaultPort(for: scheme)
        }

        static func parse(_ raw: String) -> EndpointOrigin? {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let url = URL(string: trimmed) else { return nil }
            return EndpointOrigin(url: url)
        }

        private static func defaultPort(for scheme: String) -> Int? {
            switch scheme {
            case "http": return 80
            case "https": return 443
            case "smb": return 445
            default: return nil
            }
        }
    }

    private enum CredentialState: Equatable {
        case ready
        case loading
        case unread(String)
        case missing
    }

    private struct CredentialLoadTrigger: Equatable {
        let serverID: UUID?
        let retryToken: Int
    }

    private struct EndpointSignature: Equatable {
        let kind: RemoteServer.Kind
        let address: String
    }

    private struct InputSignature: Equatable {
        let name: String
        let kind: RemoteServer.Kind
        let address: String
        let username: String
        let password: String
        let kavitaUsesAPIKey: Bool
        let kavitaAPIKey: String
        let allowsUnencryptedCredentials: Bool
    }

    private enum ConnectionTestState: Equatable {
        case idle
        case testing
        case success(itemCount: Int)
        case authFailure(title: String, message: String)
        case connectionFailure(title: String, message: String)
        case otherFailure(title: String, message: String)
    }

    init(
        servers: RemoteServerStore,
        editing: RemoteServer? = nil,
        onSaved: ((RemoteServer) -> Void)? = nil
    ) {
        self.servers = servers
        self.editing = editing
        self.onSaved = onSaved
        _name = State(initialValue: editing?.name ?? "")
        _kind = State(initialValue: editing?.kind ?? .webDAV)
        _address = State(initialValue: editing?.endpoint.absoluteString ?? "")
        _credentialState = State(initialValue: editing?.credentialID != nil ? .loading : .ready)
        _plaintextConsentEndpoint = State(initialValue: editing.flatMap { server in
            guard server.allowsUnencryptedCredentials, server.endpoint.scheme?.lowercased() == "http" else { return nil }
            return EndpointSignature(kind: server.kind, address: server.endpoint.absoluteString)
        })
    }

    private var savedOrigin: EndpointOrigin? {
        editing.flatMap { EndpointOrigin(url: $0.endpoint) }
    }

    private var isCredentialBlocked: Bool {
        switch credentialState {
        case .loading, .unread: return true
        case .ready, .missing: return false
        }
    }

    private var supportsConnection: Bool {
        RemoteLibraryCapabilities.supports(kind)
    }

    private var endpointSignature: EndpointSignature {
        EndpointSignature(kind: kind, address: address)
    }

    private var inputSignature: InputSignature {
        InputSignature(name: name, kind: kind, address: address, username: username, password: password,
                       kavitaUsesAPIKey: kavitaUsesAPIKey, kavitaAPIKey: kavitaAPIKey,
                       allowsUnencryptedCredentials: allowsUnencryptedCredentials)
    }

    private var plaintextEndpoint: EndpointSignature? {
        guard kind.usesHTTP, let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              EndpointOrigin(url: url)?.scheme == "http" else { return nil }
        return EndpointSignature(kind: kind, address: url.absoluteString)
    }

    private var allowsUnencryptedCredentials: Bool {
        guard let plaintextConsentEndpoint else { return false }
        return plaintextConsentEndpoint == plaintextEndpoint
    }

    private var plaintextConsent: Binding<Bool> {
        Binding(
            get: { allowsUnencryptedCredentials },
            set: { plaintextConsentEndpoint = $0 ? plaintextEndpoint : nil }
        )
    }

    private var hasCredentialInput: Bool {
        if kind == .kavita && kavitaUsesAPIKey {
            return !kavitaAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !password.isEmpty
    }

    private var usesInsecureTransport: Bool {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              let candidate = try? RemoteServer(name: "", kind: kind, endpoint: url) else { return false }
        return candidate.usesInsecureTransport
    }

    var body: some View {
        NavigationStack {
            Form {
                serverInfoSection
                credentialSection
                if supportsConnection {
                    connectionTestSection
                }
                if let saveError {
                    Section {
                        Label {
                            Text(saveError)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.circle.fill")
                                .accessibilityHidden(true)
                        }
                        .foregroundStyle(.red)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("저장 오류: \(saveError)")
                    }
                }
            }
            .disabled(isSaving)
            .navigationTitle(editing == nil ? "서버 추가" : "서버 편집")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(isSaving)
            .proUpgradeSheet($upgrade)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("취소") {
                        cancelTest()
                        dismiss()
                    }
                    .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("저장") {
                        saveServer()
                    }
                    .disabled(isSaving || isCredentialBlocked)
                    .accessibilityHint(
                        isCredentialBlocked
                            ? "기존 로그인 정보를 불러오거나 지운 뒤에 저장할 수 있어요."
                            : "서버 설정을 저장해요."
                    )
                }
            }
            .task(id: CredentialLoadTrigger(serverID: editing?.id, retryToken: credentialRetryToken)) {
                await loadExistingCredential()
            }
            .onChange(of: endpointSignature) { _, _ in
                dropInheritedCredentialIfOriginChanged()
                if plaintextConsentEndpoint != plaintextEndpoint { plaintextConsentEndpoint = nil }
                if kind != .smb { smbBrowser.stop() }
            }
            .onChange(of: inputSignature) { _, _ in
                cancelTest()
                validationError = nil
                saveError = nil
            }
            .onDisappear {
                cancelTest()
                smbBrowser.stop()
            }
        }
    }

    private var serverInfoSection: some View {
        Section {
            VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                Text("서버 이름")
                    .font(ReadingTypography.label)
                    .foregroundStyle(ReadingColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityHidden(true)
                TextField("서버 이름", text: $name, prompt: Text("예: 집 NAS"))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
            }

            Picker("연결 방식", selection: kindSelection) {
                ForEach(RemoteServer.Kind.allCases.filter {
                    RemoteLibraryCapabilities.supports($0) || $0 == editing?.kind
                }, id: \.self) { option in
                    Group {
                        if option != kind && !serverDecision(for: option).isAllowed {
                            Label(option.displayName, systemImage: "lock.fill")
                        } else {
                            Text(option.displayName)
                        }
                    }
                    .tag(option)
                }
            }
            .frame(minHeight: ReadingSpacing.minTouchTarget)

            VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                Text("서버 주소")
                    .font(ReadingTypography.label)
                    .foregroundStyle(ReadingColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityHidden(true)
                TextField("서버 주소", text: $address, prompt: Text(kind.addressPlaceholder))
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
                    .accessibilityHint("프로토콜을 포함한 전체 서버 주소를 입력해요. 예: \(kind.addressPlaceholder)")
            }

            if kind == .smb && supportsConnection { smbDiscovery }

            if let validationError {
                Label {
                    Text(validationError)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.circle.fill")
                        .accessibilityHidden(true)
                }
                .font(ReadingTypography.label)
                .foregroundStyle(.red)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("입력 오류: \(validationError)")
            }

            if usesInsecureTransport {
                Label {
                    Text("HTTP(http://) 연결은 암호화되지 않아요. 집·회사처럼 믿을 수 있는 로컬 네트워크에서만 사용하고, 외부에서는 HTTPS(https://)를 사용해 주세요.")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .accessibilityHidden(true)
                }
                .font(ReadingTypography.label)
                .foregroundStyle(.orange)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("보안 경고. HTTP 연결은 암호화되지 않아요. 집·회사처럼 믿을 수 있는 로컬 네트워크에서만 사용하고, 외부에서는 HTTPS를 사용해 주세요.")
            }

            if !supportsConnection {
                Label {
                    Text("아직 SMB 연결을 지원하지 않아요. 저장된 설정은 편집할 수 있어요. 연결하려면 WebDAV 또는 OPDS를 이용해 주세요.")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "info.circle")
                        .accessibilityHidden(true)
                }
                .font(ReadingTypography.label)
                .foregroundStyle(ReadingColor.muted)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("안내: 아직 SMB 연결을 지원하지 않아요. 저장된 설정은 편집할 수 있어요. 연결하려면 WebDAV 또는 OPDS를 이용해 주세요.")
            }
        } header: {
            Text("서버 정보")
        } footer: {
            if kind == .smb {
                Text("서버 주소 뒤에 공유 폴더 이름을 입력해 주세요. 예: \(kind.addressPlaceholder)")
            } else {
                Text("주소에는 사용자 이름, 비밀번호, 쿼리(?), 프래그먼트(#)를 넣지 마세요.")
            }
        }
    }

    @ViewBuilder
    private var smbDiscovery: some View {
        Button {
            if smbBrowser.isBrowsing { smbBrowser.stop() } else { smbBrowser.start() }
        } label: {
            Label(smbBrowser.isBrowsing ? "검색 중지" : "주변 SMB 서버 찾기",
                  systemImage: smbBrowser.isBrowsing ? "stop.circle" : "network")
                .frame(minHeight: ReadingSpacing.minTouchTarget)
        }
        if smbBrowser.isResolving || (smbBrowser.isBrowsing && smbBrowser.services.isEmpty && smbBrowser.message == nil) {
            ProgressView(smbBrowser.isResolving ? "서버 주소를 확인하는 중…" : "주변 서버를 찾는 중…")
        }
        if let message = smbBrowser.message {
            Text(message).font(ReadingTypography.label).foregroundStyle(ReadingColor.muted)
        }
        ForEach(smbBrowser.services) { service in
            Button {
                smbBrowser.pick(service) { serviceName, url in
                    self.address = url.absoluteString + "/"
                    if self.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { self.name = serviceName }
                }
            } label: {
                Label(service.name, systemImage: "server.rack")
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
            }
            .disabled(smbBrowser.isResolving)
        }
    }

    private var credentialSection: some View {
        Section {
            switch credentialState {
            case .loading:
                HStack(spacing: ReadingSpacing.item) {
                    ProgressView()
                        .accessibilityHidden(true)
                    Text("저장된 로그인 정보를 불러오는 중…")
                        .font(ReadingTypography.label)
                        .foregroundStyle(ReadingColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(minHeight: ReadingSpacing.minTouchTarget)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("저장된 로그인 정보를 불러오는 중이에요")
            case let .unread(message):
                VStack(alignment: .leading, spacing: ReadingSpacing.item) {
                    VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                        Label {
                            Text(message)
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "lock.slash.fill")
                                .accessibilityHidden(true)
                        }
                        .font(ReadingTypography.label)
                        .foregroundStyle(.orange)

                        Text("기존 로그인 정보를 잃지 않도록 저장을 잠시 막아 두었어요. 기기 잠금을 풀고 다시 불러오거나, 로그인 정보를 지운 뒤 저장할 수 있어요.")
                            .font(ReadingTypography.label)
                            .foregroundStyle(ReadingColor.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("보안 저장소 오류: \(message). 기존 로그인 정보를 잃지 않도록 저장을 잠시 막아 두었어요. 기기 잠금을 풀고 다시 불러오거나, 로그인 정보를 지운 뒤 저장할 수 있어요.")

                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                            retryCredentialButton(allowWrap: true)
                            clearUnreadCredentialButton(allowWrap: true)
                        }
                    } else {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: ReadingSpacing.item) {
                                retryCredentialButton(allowWrap: false)
                                clearUnreadCredentialButton(allowWrap: false)
                            }
                            VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                                retryCredentialButton(allowWrap: true)
                                clearUnreadCredentialButton(allowWrap: true)
                            }
                        }
                    }
                }
                .padding(.vertical, ReadingSpacing.tight)
            case .ready, .missing:
                if credentialState == .missing {
                    Label {
                        Text("이 기기에서 저장된 로그인 정보를 찾지 못했어요. 기기 복원 등으로 보안 저장소가 비었을 수 있으니 비밀번호를 다시 입력해 주세요.")
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .accessibilityHidden(true)
                    }
                    .font(ReadingTypography.label)
                    .foregroundStyle(.orange)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("안내: 이 기기에서 저장된 로그인 정보를 찾지 못했어요. 기기 복원 등으로 보안 저장소가 비었을 수 있으니 비밀번호를 다시 입력해 주세요.")
                }

                if let originChangedNotice {
                    Label {
                        Text(originChangedNotice)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "info.circle")
                            .accessibilityHidden(true)
                    }
                    .font(ReadingTypography.label)
                    .foregroundStyle(.orange)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("안내: \(originChangedNotice)")
                }

                if kind == .kavita {
                    Picker("로그인 방식", selection: $kavitaUsesAPIKey) {
                        Text("사용자 이름 및 비밀번호").tag(false)
                        Text("API 키").tag(true)
                    }
                    .frame(minHeight: ReadingSpacing.minTouchTarget)
                }
                if kind == .kavita && kavitaUsesAPIKey {
                    VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                        Text("Kavita API 키").font(ReadingTypography.label).foregroundStyle(ReadingColor.muted)
                            .accessibilityHidden(true)
                        SecureField("Kavita API 키", text: $kavitaAPIKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                            .frame(minHeight: ReadingSpacing.minTouchTarget)
                    }
                } else {
                    passwordFields
                }
                if plaintextEndpoint != nil && hasCredentialInput {
                    Toggle("암호화되지 않은 연결 허용", isOn: plaintextConsent)
                        .frame(minHeight: ReadingSpacing.minTouchTarget)
                    Label {
                        Text("HTTP로 로그인 정보를 보내면 같은 네트워크의 다른 사람이 볼 수 있어요.")
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .accessibilityHidden(true)
                    }
                    .font(ReadingTypography.label)
                    .foregroundStyle(.orange)
                    .accessibilityElement(children: .combine)
                }
            }
        } header: {
            Text("로그인 정보")
        } footer: {
            Text("비밀번호와 API 키는 이 기기의 보안 저장소(Keychain)에만 보관되며 백업에는 포함되지 않아요.")
        }
    }

    @ViewBuilder
    private var passwordFields: some View {
        let userLabel = kind == .kavita ? String(localized: "사용자 이름") : String(localized: "사용자 이름 (선택)")
        let passwordLabel = kind == .kavita ? String(localized: "비밀번호") : String(localized: "비밀번호 (선택)")
        VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
            Text(userLabel)
                .font(ReadingTypography.label)
                .foregroundStyle(ReadingColor.muted)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
            TextField("사용자 이름", text: $username)
                .textContentType(.username)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .frame(minHeight: ReadingSpacing.minTouchTarget)
                .accessibilityLabel(userLabel)
        }
        VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
            Text(passwordLabel)
                .font(ReadingTypography.label)
                .foregroundStyle(ReadingColor.muted)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
            SecureField("비밀번호", text: $password)
                .textContentType(.password)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .frame(minHeight: ReadingSpacing.minTouchTarget)
                .accessibilityLabel(passwordLabel)
        }
    }

    private func retryCredentialButton(allowWrap: Bool) -> some View {
        Button {
            credentialRetryToken += 1
        } label: {
            Label("다시 불러오기", systemImage: "arrow.clockwise")
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: !allowWrap, vertical: true)
                .frame(maxWidth: allowWrap ? .infinity : nil, minHeight: ReadingSpacing.minTouchTarget, alignment: allowWrap ? .leading : .center)
        }
        .buttonStyle(.bordered)
        .accessibilityHint("보안 저장소에서 기존 로그인 정보를 다시 읽어와요.")
    }

    private func clearUnreadCredentialButton(allowWrap: Bool) -> some View {
        Button(role: .destructive) {
            username = ""
            password = ""
            kavitaAPIKey = ""
            inheritedOrigin = nil
            originChangedNotice = nil
            credentialState = .ready
        } label: {
            Label("로그인 정보 지우기", systemImage: "trash")
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: !allowWrap, vertical: true)
                .frame(maxWidth: allowWrap ? .infinity : nil, minHeight: ReadingSpacing.minTouchTarget, alignment: allowWrap ? .leading : .center)
        }
        .buttonStyle(.bordered)
        .accessibilityHint("기존 로그인 정보를 비우고 새로 입력하거나 없이 저장할 수 있게 해요.")
    }

    private var connectionTestSection: some View {
        Section {
            Button {
                runConnectionTest()
            } label: {
                HStack(spacing: ReadingSpacing.tight) {
                    if testState == .testing {
                        ProgressView()
                            .accessibilityHidden(true)
                        Text("연결을 확인하는 중…")
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Label {
                            Text("연결 테스트")
                                .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "network")
                                .accessibilityHidden(true)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(minHeight: ReadingSpacing.minTouchTarget)
                .contentShape(Rectangle())
            }
            .disabled(isSaving || isCredentialBlocked || testState == .testing)
            .accessibilityLabel(testState == .testing ? "서버 연결을 확인하는 중이에요" : "연결 테스트")
            .accessibilityHint(
                testState == .testing
                    ? ""
                    : "입력한 주소와 로그인 정보로 서버에 접속할 수 있는지 확인해요."
            )

            testResultView
        } header: {
            Text("연결 확인")
        }
    }

    @ViewBuilder
    private var testResultView: some View {
        switch testState {
        case .idle, .testing:
            EmptyView()
        case let .success(itemCount):
            VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                Label("연결 성공", systemImage: "checkmark.circle.fill")
                    .font(ReadingTypography.body.weight(.semibold))
                    .foregroundStyle(.green)
                Text(
                    itemCount == 0
                        ? "서버에 연결되었어요. 최상위 경로에 표시할 항목이 아직 없어요."
                        : "서버에 연결되었어요. 항목 \(itemCount)개를 확인했어요."
                )
                .font(ReadingTypography.label)
                .foregroundStyle(ReadingColor.muted)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, ReadingSpacing.tight)
            .accessibilityElement(children: .combine)
        case let .authFailure(title, message):
            VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                Label(title, systemImage: "lock.slash.fill")
                    .font(ReadingTypography.body.weight(.semibold))
                    .foregroundStyle(.orange)
                Text(message)
                    .font(ReadingTypography.label)
                    .foregroundStyle(ReadingColor.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, ReadingSpacing.tight)
            .accessibilityElement(children: .combine)
        case let .connectionFailure(title, message):
            VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                Label(title, systemImage: "wifi.exclamationmark")
                    .font(ReadingTypography.body.weight(.semibold))
                    .foregroundStyle(.red)
                Text(message)
                    .font(ReadingTypography.label)
                    .foregroundStyle(ReadingColor.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, ReadingSpacing.tight)
            .accessibilityElement(children: .combine)
        case let .otherFailure(title, message):
            VStack(alignment: .leading, spacing: ReadingSpacing.tight) {
                Label(title, systemImage: "exclamationmark.circle.fill")
                    .font(ReadingTypography.body.weight(.semibold))
                    .foregroundStyle(.red)
                Text(message)
                    .font(ReadingTypography.label)
                    .foregroundStyle(ReadingColor.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, ReadingSpacing.tight)
            .accessibilityElement(children: .combine)
        }
    }

    private func loadExistingCredential() async {
        guard let editing, editing.credentialID != nil else {
            credentialState = .ready
            return
        }
        credentialState = .loading
        do {
            if let existing = try await servers.credential(for: editing) {
                guard !Task.isCancelled else { return }
                let origin = savedOrigin
                if let origin, EndpointOrigin.parse(address) != origin || kind != editing.kind {
                    username = ""
                    password = ""
                    kavitaAPIKey = ""
                    inheritedOrigin = nil
                    originChangedNotice = String(localized: "서버 주소가 바뀌어 기존 로그인 정보를 비웠어요. 새 주소의 로그인 정보를 다시 입력해 주세요.")
                } else {
                    if editing.kind == .kavita && existing.username.isEmpty {
                        kavitaUsesAPIKey = true
                        kavitaAPIKey = existing.password
                    } else {
                        username = existing.username
                        password = existing.password
                    }
                    inheritedOrigin = origin
                    originChangedNotice = nil
                }
                credentialState = .ready
            } else {
                guard !Task.isCancelled else { return }
                inheritedOrigin = nil
                credentialState = .missing
            }
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            inheritedOrigin = nil
            credentialState = .unread(RemoteErrorText.message(for: error))
        }
    }

    private func dropInheritedCredentialIfOriginChanged() {
        guard let inheritedOrigin else { return }
        if EndpointOrigin.parse(address) != inheritedOrigin || kind != editing?.kind {
            username = ""
            password = ""
            kavitaAPIKey = ""
            self.inheritedOrigin = nil
            originChangedNotice = String(localized: "서버 주소가 바뀌어 기존 로그인 정보를 비웠어요. 새 주소의 로그인 정보를 다시 입력해 주세요.")
        }
    }

    private func cancelTest() {
        testToken = UUID()
        testTask?.cancel()
        testTask = nil
        if testState != .idle {
            testState = .idle
        }
    }

    private func validatedInput(requireName: Bool) -> Result<(server: RemoteServer, credential: RemoteCredential?), ValidationMessage> {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if requireName && trimmedName.isEmpty {
            return .failure(ValidationMessage(String(localized: "서버 이름을 입력해 주세요.")))
        }
        let trimmedAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAddress.isEmpty else {
            return .failure(ValidationMessage(String(localized: "서버 주소를 입력해 주세요.")))
        }
        guard let url = URL(string: trimmedAddress) else {
            return .failure(ValidationMessage(String(localized: "올바른 주소 형식이 아니에요. 공백이나 잘못된 문자가 없는지 확인해 주세요.")))
        }

        if let inheritedOrigin, EndpointOrigin(url: url) != inheritedOrigin || kind != editing?.kind {
            username = ""
            password = ""
            kavitaAPIKey = ""
            self.inheritedOrigin = nil
            originChangedNotice = String(localized: "서버 주소가 바뀌어 기존 로그인 정보를 비웠어요. 새 주소의 로그인 정보를 다시 입력해 주세요.")
        }

        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let credential: RemoteCredential?
        if kind == .kavita && kavitaUsesAPIKey {
            let key = kavitaAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else { return .failure(ValidationMessage(String(localized: "Kavita API 키를 입력해 주세요."))) }
            credential = RemoteCredential(kavitaAPIKey: key)
        } else {
            if kind == .kavita && (trimmedUser.isEmpty || password.isEmpty) {
                return .failure(ValidationMessage(String(localized: "Kavita 사용자 이름과 비밀번호를 입력해 주세요.")))
            }
            credential = (trimmedUser.isEmpty && password.isEmpty) ? nil : RemoteCredential(username: trimmedUser, password: password)
        }

        do {
            let server = try RemoteServer(
                // An unsaved test must not inherit or modify the saved server's live consent.
                id: (requireName ? editing?.id : nil) ?? UUID(),
                name: trimmedName.isEmpty ? "테스트 서버" : trimmedName,
                kind: kind,
                endpoint: url,
                credentialID: credential == nil ? nil : (editing?.credentialID ?? UUID()),
                allowsUnencryptedCredentials: allowsUnencryptedCredentials
            )
            if kind == .smb, (try? SMBPath(url: url)) == nil {
                return .failure(ValidationMessage(String(localized: "서버 주소 뒤에 공유 폴더 이름을 입력해 주세요. 예: \(kind.addressPlaceholder)")))
            }
            // Allow an existing server to revoke consent, but require opt-in for a new HTTP destination.
            if requireName, credential != nil, url.scheme?.lowercased() == "http", !server.allowsUnencryptedCredentials,
               editing?.endpoint != url || editing?.kind != kind {
                return .failure(ValidationMessage(RemoteErrorText.message(for: RemoteLibraryError.plaintextCredentialsNotAllowed)))
            }
            return .success((server, credential))
        } catch let error as RemoteServer.ConfigurationError {
            return .failure(ValidationMessage(Self.message(for: error, kind: kind)))
        } catch {
            return .failure(ValidationMessage(String(localized: "서버 주소를 확인할 수 없어요.")))
        }
    }

    private struct ValidationMessage: Error {
        let text: String
        init(_ text: String) { self.text = text }
    }

    private static func message(for error: RemoteServer.ConfigurationError, kind: RemoteServer.Kind) -> String {
        switch error {
        case .endpointMustBeAbsoluteWithHost:
            return String(localized: "프로토콜과 서버 호스트가 포함된 전체 주소를 입력해 주세요. (예: \(kind.addressPlaceholder))")
        case .endpointSchemeNotAllowed:
            switch kind {
            case .webDAV, .opds, .komga, .kavita:
                return String(localized: "주소는 https:// 또는 http://로 시작해야 해요.")
            case .smb:
                return String(localized: "SMB 주소는 smb://로 시작해야 해요.")
            }
        case .endpointContainsUserInfo:
            return String(localized: "주소 안에 사용자 이름이나 비밀번호를 넣지 말고 아래 로그인 입력란을 사용해 주세요.")
        case .endpointContainsQueryOrFragment:
            return String(localized: "서버 주소에는 쿼리(?)나 프래그먼트(#)를 포함할 수 없어요.")
        }
    }

    private func runConnectionTest() {
        guard supportsConnection, !isCredentialBlocked else { return }
        cancelTest()
        validationError = nil
        saveError = nil
        switch validatedInput(requireName: false) {
        case let .failure(error):
            validationError = error.text
            return
        case let .success(candidate):
            testState = .testing
            let token = UUID()
            testToken = token
            testTask = Task {
                defer {
                    if testToken == token {
                        testTask = nil
                    }
                }
                do {
                    let remoteLibrary = try servers.makeLibrary(for: candidate.server, credential: candidate.credential)
                    let listing = try await remoteLibrary.list(nil, on: candidate.server)
                    guard testToken == token, !Task.isCancelled else { return }
                    testState = .success(itemCount: listing.items.count)
                    UIAccessibility.post(notification: .announcement, argument: String(localized: "서버 연결에 성공했어요."))
                } catch {
                    guard testToken == token, !Task.isCancelled, !(error is CancellationError) else { return }
                    let title = RemoteErrorText.title(for: error)
                    let message = RemoteErrorText.message(for: error)
                    if let remoteError = error as? RemoteLibraryError {
                        if remoteError.isAuthenticationError {
                            testState = .authFailure(title: title, message: message)
                        } else if remoteError.category == .connection {
                            testState = .connectionFailure(title: title, message: message)
                        } else {
                            testState = .otherFailure(title: title, message: message)
                        }
                    } else if error is URLError {
                        testState = .connectionFailure(title: title, message: message)
                    } else {
                        testState = .otherFailure(title: title, message: message)
                    }
                    UIAccessibility.post(notification: .announcement, argument: String(localized: "연결 테스트 실패. \(title)"))
                }
            }
        }
    }

    private func saveServer() {
        guard !isCredentialBlocked else { return }
        if let feature = serverDecision(for: kind).requiredFeature {
            pro.present(feature)
            return
        }
        cancelTest()
        validationError = nil
        saveError = nil
        switch validatedInput(requireName: true) {
        case let .failure(error):
            validationError = error.text
            return
        case let .success(candidate):
            isSaving = true
            Task {
                defer { isSaving = false }
                do {
                    let saved = try await servers.save(
                        id: editing?.id,
                        name: candidate.server.name,
                        kind: candidate.server.kind,
                        endpoint: candidate.server.endpoint,
                        credential: candidate.credential,
                        allowsUnencryptedCredentials: candidate.server.allowsUnencryptedCredentials
                    )
                    onSaved?(saved)
                    dismiss()
                } catch let error as RemoteServer.ConfigurationError {
                    validationError = Self.message(for: error, kind: candidate.server.kind)
                } catch {
                    saveError = RemoteErrorText.message(for: error)
                }
            }
        }
    }
}
