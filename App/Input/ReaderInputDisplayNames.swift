import Foundation
import ReaderCore

extension ReaderRemoteCommand {
    var inputTitle: String {
        switch self {
        case .previousPage: return String(localized: "이전 페이지")
        case .nextPage: return String(localized: "다음 페이지")
        case .toggleAutoScroll: return String(localized: "자동 스크롤 켜기/끄기")
        case .toggleTTS: return String(localized: "읽어 주기 켜기/멈추기")
        case .addBookmark: return String(localized: "책갈피 추가")
        case .toggleDimScreen: return String(localized: "화면 어둡게 켜기/끄기")
        }
    }

    var inputSymbol: String {
        switch self {
        case .previousPage: return "chevron.backward"
        case .nextPage: return "chevron.forward"
        case .toggleAutoScroll: return "arrow.down.to.line"
        case .toggleTTS: return "speaker.wave.2"
        case .addBookmark: return "bookmark"
        case .toggleDimScreen: return "moon"
        }
    }

    var isPageTurn: Bool { self == .previousPage || self == .nextPage }
}

extension ViewerSettings.HardwareInput.GamepadButton {
    var inputTitle: String {
        switch self {
        case .dpadUp: return String(localized: "방향 버튼 위")
        case .dpadDown: return String(localized: "방향 버튼 아래")
        case .dpadLeft: return String(localized: "방향 버튼 왼쪽")
        case .dpadRight: return String(localized: "방향 버튼 오른쪽")
        case .leftShoulder: return String(localized: "L 버튼")
        case .rightShoulder: return String(localized: "R 버튼")
        case .leftTrigger: return String(localized: "L 트리거")
        case .rightTrigger: return String(localized: "R 트리거")
        case .buttonA: return String(localized: "A 버튼")
        case .buttonB: return String(localized: "B 버튼")
        case .buttonX: return String(localized: "X 버튼")
        case .buttonY: return String(localized: "Y 버튼")
        }
    }
}
