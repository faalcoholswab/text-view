import Combine
import Foundation
import Network
import RemoteKit

@MainActor
final class SMBBonjourBrowser: NSObject, ObservableObject, @preconcurrency NetServiceDelegate {
    struct Service: Hashable, Identifiable, Sendable {
        let name: String
        let type: String
        let domain: String
        var id: Self { self }
    }

    @Published private(set) var services: [Service] = []
    @Published private(set) var isBrowsing = false
    @Published private(set) var isResolving = false
    @Published private(set) var message: String?

    private var browser: NWBrowser?
    private var browseID = UUID()
    private var resolver: NetService?
    private var pick: ((String, URL) -> Void)?

    func start() {
        stop()
        let id = browseID
        let browser = NWBrowser(for: .bonjour(type: "_smb._tcp", domain: nil), using: .tcp)
        self.browser = browser
        isBrowsing = true
        browser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, self.browseID == id else { return }
                self.update(state)
            }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let services = Set(results.compactMap { result -> Service? in
                guard case let .service(name, type, domain, _) = result.endpoint else { return nil }
                return Service(name: name, type: type, domain: domain)
            })
            Task { @MainActor in
                guard let self, self.browseID == id else { return }
                self.services = services.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            }
        }
        browser.start(queue: .main)
    }

    func stop() {
        browseID = UUID()
        browser?.cancel()
        browser = nil
        services = []
        isBrowsing = false
        message = nil
        stopResolving()
    }

    func pick(_ service: Service, onResolved: @escaping (String, URL) -> Void) {
        guard isBrowsing, services.contains(service) else { return }
        stopResolving()
        message = nil
        let resolver = NetService(domain: service.domain,
                                  type: service.type.hasSuffix(".") ? service.type : service.type + ".",
                                  name: service.name)
        self.resolver = resolver
        pick = onResolved
        isResolving = true
        resolver.delegate = self
        resolver.schedule(in: .main, forMode: .common)
        resolver.resolve(withTimeout: 5)
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard sender === resolver else { return }
        var parts = URLComponents()
        parts.scheme = "smb"
        parts.host = sender.hostName.map { $0.hasSuffix(".") ? String($0.dropLast()) : $0 }
        if (1...65_535).contains(sender.port), sender.port != SMBPath.defaultPort { parts.port = sender.port }
        guard let address = parts.url, let host = parts.host, !host.isEmpty, sender.port > 0 else {
            resolutionFailed()
            return
        }
        let callback = pick
        stop()
        callback?(sender.name, address)
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        guard sender === resolver else { return }
        resolutionFailed()
    }

    private func update(_ state: NWBrowser.State) {
        switch state {
        case .ready:
            message = nil
        case .waiting:
            message = String(localized: "검색을 기다리는 중이에요. 로컬 네트워크 접근 권한과 Wi-Fi를 확인해 주세요.")
        case .failed:
            stop()
            message = String(localized: "주변 서버를 검색할 수 없어요. 로컬 네트워크 접근 권한을 확인하거나 주소를 직접 입력해 주세요.")
        default:
            break
        }
    }

    private func resolutionFailed() {
        stopResolving()
        message = String(localized: "선택한 서버의 주소를 찾지 못했어요. 다시 선택하거나 주소를 직접 입력해 주세요.")
    }

    private func stopResolving() {
        resolver?.delegate = nil
        resolver?.stop()
        resolver?.remove(from: .main, forMode: .common)
        resolver = nil
        pick = nil
        isResolving = false
    }
}
