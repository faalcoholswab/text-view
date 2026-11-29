import Foundation
import MonetizationKit
import SwiftUI

/// What the contextual upgrade sheet draws for a feature.
enum ProFeaturePreview {
    case marginCrop
    case typography
    case iCloudSync
    case onDeviceAI
    case summary
}

extension ProFeature {
    var title: String {
        switch self {
        case .extendedFormats: return String(localized: "더 많은 파일 형식")
        case .pdfOCRReflow: return String(localized: "PDF 글자 인식 리플로우")
        case .encodingConversion: return String(localized: "인코딩 일괄 변환")
        case .openInPlace: return String(localized: "원본 연결 가져오기")
        case .customFonts: return String(localized: "내 글꼴 가져오기")
        case .customThemes: return String(localized: "나만의 색 테마")
        case .verticalText: return String(localized: "세로쓰기")
        case .twoPageSpread: return String(localized: "두 쪽 펼침")
        case .marginCrop: return String(localized: "여백 자동 자르기")
        case .comicPanelZoom: return String(localized: "만화 한 컷씩 읽기")
        case .smoothAutoScroll: return String(localized: "부드러운 자동 스크롤")
        case .rsvp: return String(localized: "빠르게 읽기 (RSVP)")
        case .annotations: return String(localized: "형광펜과 메모")
        case .advancedTTS: return String(localized: "고급 읽어 주기")
        case .unlimitedOrganization: return String(localized: "무제한 폴더·모음집·태그")
        case .autoSeries: return String(localized: "자동 시리즈 묶기")
        case .secretVault: return String(localized: "비밀 서재")
        case .iCloudSync: return String(localized: "iCloud 동기화")
        case .unlimitedRemoteServers: return String(localized: "NAS·서버 무제한 연결")
        case .remoteZipStreaming: return String(localized: "원격 만화 바로 보기")
        case .wifiDownload: return String(localized: "Wi-Fi 내려받기와 QR 연결")
        case .hardwareInputs: return String(localized: "볼륨 버튼·게임 컨트롤러·뒷면 탭")
        case .bonjourRemote: return String(localized: "기기 간 리모컨")
        case .ecosystem: return String(localized: "위젯·단축어·공유")
        case .onDeviceAI: return String(localized: "온디바이스 AI")
        }
    }

    var summary: String {
        switch self {
        case .extendedFormats:
            return String(localized: "CBR, CB7, Markdown, MOBI·AZW3·PDB, FB2, DOCX 파일도 서재에 바로 가져와요. TXT, EPUB, PDF, HTML, CBZ·ZIP은 언제나 무료예요.")
        case .pdfOCRReflow:
            return String(localized: "스캔한 PDF의 글자를 인식해 화면 폭에 맞게 다시 흘려 보여 줘요.")
        case .encodingConversion:
            return String(localized: "여러 TXT 파일을 UTF-8로 한 번에 바꾸고 원본은 백업으로 남겨요.")
        case .openInPlace:
            return String(localized: "파일을 복사하지 않고 원래 위치에 연결해 기기 저장 공간을 아껴요.")
        case .customFonts:
            return String(localized: "TTF·OTF·TTC 글꼴 파일을 가져와 텍스트와 전자책에 써요. 시스템 글꼴은 언제나 무료예요.")
        case .customThemes:
            return String(localized: "배경색과 글자색을 직접 고르고 테마로 저장해요. 기본 테마 4종은 언제나 무료예요.")
        case .verticalText:
            return String(localized: "한국어·일본어 책을 위에서 아래로, 오른쪽에서 왼쪽으로 읽어요.")
        case .twoPageSpread:
            return String(localized: "가로 화면과 iPad에서 만화와 TXT·EPUB 책을 두 쪽씩 나란히 펼쳐 봐요.")
        case .marginCrop:
            return String(localized: "PDF와 만화의 빈 여백을 잘라 본문과 그림을 더 크게 보여 줘요.")
        case .comicPanelZoom:
            return String(localized: "만화 컷을 읽는 순서대로 하나씩 확대해 보여 줘요.")
        case .smoothAutoScroll:
            return String(localized: "원하는 속도로 화면이 부드럽게 흘러가요.")
        case .rsvp:
            return String(localized: "낱말을 한 자리에 차례로 띄워 빠르게 읽어요.")
        case .annotations:
            return String(localized: "문장에 형광펜을 칠하고 메모를 남긴 뒤 Markdown·Readwise·Obsidian으로 내보내요.")
        case .advancedTTS:
            return String(localized: "책마다 다른 음성, 음성 높이, 수면 타이머를 써요. 기본 읽어 주기는 언제나 무료예요.")
        case .unlimitedOrganization:
            return String(localized: "폴더 \(FreeAllowance.standard.folders)개, 모음집 \(FreeAllowance.standard.collections)개, 태그 \(FreeAllowance.standard.tags)개를 넘어 마음껏 정리해요. 이미 만든 항목은 그대로 쓸 수 있어요.")
        case .autoSeries:
            return String(localized: "제목에서 시리즈와 권수를 찾아 서재를 자동으로 묶어요.")
        case .secretVault:
            return String(localized: "책을 잠긴 비밀 서재로 옮겨 따로 보관해요. 이미 넣어 둔 책은 언제든 열고 읽을 수 있어요.")
        case .iCloudSync:
            return String(localized: "읽은 위치, 책갈피, 주석과 책 파일을 내 iPhone과 iPad 사이에 이어 줘요.")
        case .unlimitedRemoteServers:
            return String(localized: "SMB, Komga, Kavita와 클라우드를 포함해 서버를 원하는 만큼 연결해요. WebDAV 또는 OPDS 서버 1개는 언제나 무료예요.")
        case .remoteZipStreaming:
            return String(localized: "NAS의 만화를 내려받지 않고 바로 열어 기기 용량을 아껴요.")
        case .wifiDownload:
            return String(localized: "같은 Wi-Fi의 컴퓨터로 책을 내려받고 QR 코드로 바로 연결해요. Wi-Fi 업로드는 언제나 무료예요.")
        case .hardwareInputs:
            return String(localized: "볼륨 버튼, 게임 컨트롤러, 뒷면 두드리기로 쪽을 넘겨요. 키보드 단축키는 언제나 무료예요.")
        case .bonjourRemote:
            return String(localized: "다른 iPhone이나 iPad를 리모컨으로 써서 쪽을 넘겨요.")
        case .ecosystem:
            return String(localized: "위젯, 단축어와 공유 확장으로 어디서든 이어 읽어요.")
        case .onDeviceAI:
            return String(localized: "기기 안에서 책을 번역하고 흐린 만화를 선명하게 해요. 내용은 기기 밖으로 나가지 않아요.")
        }
    }

    var systemImage: String {
        switch self {
        case .extendedFormats: return "doc.on.doc"
        case .pdfOCRReflow: return "doc.text.viewfinder"
        case .encodingConversion: return "character.textbox"
        case .openInPlace: return "link"
        case .customFonts: return "textformat"
        case .customThemes: return "paintpalette"
        case .verticalText: return "text.alignright"
        case .twoPageSpread: return "book"
        case .marginCrop: return "crop"
        case .comicPanelZoom: return "rectangle.and.text.magnifyingglass"
        case .smoothAutoScroll: return "arrow.down.to.line"
        case .rsvp: return "bolt.horizontal"
        case .annotations: return "highlighter"
        case .advancedTTS: return "person.wave.2"
        case .unlimitedOrganization: return "folder.badge.plus"
        case .autoSeries: return "books.vertical"
        case .secretVault: return "lock.rectangle.stack"
        case .iCloudSync: return "icloud"
        case .unlimitedRemoteServers: return "externaldrive.connected.to.line.below"
        case .remoteZipStreaming: return "play.rectangle.on.rectangle"
        case .wifiDownload: return "qrcode"
        case .hardwareInputs: return "gamecontroller"
        case .bonjourRemote: return "appletvremote.gen4"
        case .ecosystem: return "applewatch"
        case .onDeviceAI: return "sparkles"
        }
    }

    var preview: ProFeaturePreview {
        switch self {
        case .marginCrop, .twoPageSpread, .comicPanelZoom: return .marginCrop
        case .customFonts, .verticalText, .customThemes: return .typography
        case .iCloudSync: return .iCloudSync
        case .onDeviceAI: return .onDeviceAI
        default: return .summary
        }
    }
}

/// The highlights the paywall lists, in the plan's order.
enum ProFeatureGroup: CaseIterable, Identifiable {
    case formats, viewer, tools, library, remote, ecosystem

    var id: Self { self }

    var title: String {
        switch self {
        case .formats: return String(localized: "포맷")
        case .viewer: return String(localized: "뷰어")
        case .tools: return String(localized: "독서 도구")
        case .library: return String(localized: "서재·동기화")
        case .remote: return String(localized: "원격·전송")
        case .ecosystem: return String(localized: "생태계·AI")
        }
    }

    var features: [ProFeature] {
        switch self {
        case .formats: return [.extendedFormats, .pdfOCRReflow, .encodingConversion, .openInPlace]
        case .viewer: return [.customFonts, .customThemes, .verticalText, .twoPageSpread, .marginCrop, .comicPanelZoom, .smoothAutoScroll, .rsvp]
        case .tools: return [.annotations, .advancedTTS]
        case .library: return [.unlimitedOrganization, .autoSeries, .secretVault, .iCloudSync]
        case .remote: return [.unlimitedRemoteServers, .remoteZipStreaming, .wifiDownload]
        case .ecosystem: return [.hardwareInputs, .bonjourRemote, .ecosystem, .onDeviceAI]
        }
    }
}

extension FreeCapability {
    var paywallTitle: String? {
        switch self {
        case .noAds: return String(localized: "광고 없음")
        case .coreFormats: return String(localized: "TXT·EPUB·PDF·HTML·CBZ 무제한")
        case .cjkEncodings: return String(localized: "한중일 인코딩 \(FreeCapability.cjkEncodingCount)종 자동 판별")
        case .basicThemes: return String(localized: "기본 테마 4종")
        case .systemFonts: return String(localized: "시스템 글꼴")
        case .tocSearchBookmarks: return String(localized: "목차·검색·책갈피")
        case .basicAutoPageTurn: return nil // Retired; kept in the shared capability catalog.
        case .singlePageAndWebtoon: return String(localized: "한 쪽·웹툰 보기")
        case .basicTTS: return String(localized: "기본 읽어 주기")
        case .systemDictionary: return String(localized: "시스템 사전")
        case .basicLibrary: return String(localized: "기본 서재")
        case .appLock: return String(localized: "앱 잠금")
        case .localJSONBackup: return String(localized: "기기 백업")
        case .wifiUpload: return String(localized: "Wi-Fi 업로드")
        case .singleRemoteServer: return String(localized: "WebDAV·OPDS 서버 1개")
        case .accessibility: return String(localized: "모든 손쉬운 사용 기능")
        case .keyboardShortcuts: return String(localized: "키보드 단축키")
        }
    }
}

/// One line describing the current entitlement, shared by Settings and the paywall.
enum ProStatusText {
    static func title(_ status: EntitlementStatus) -> String {
        switch status {
        case .unknown, .loading: return String(localized: "구매 정보를 확인하는 중")
        case let .sideload(previewing):
            return previewing ? String(localized: "무료 모드 미리보기 중") : String(localized: "모든 Pro 기능 사용 중")
        case let .pro(grant):
            switch grant.source {
            case .lifetime:
                return grant.isFamilyShared ? String(localized: "Pro 평생 소장 · 가족 공유") : String(localized: "Pro 평생 소장")
            case .trial: return String(localized: "Pro 무료 체험 중")
            case .annual:
                return grant.isFamilyShared ? String(localized: "Pro 연간 패스 · 가족 공유") : String(localized: "Pro 연간 패스")
            }
        case let .free(reason):
            switch reason {
            case .neverPurchased: return String(localized: "무료 버전 · 광고 없음")
            case .expired: return String(localized: "연간 패스가 끝났어요")
            case .refunded: return String(localized: "환불되어 무료 버전으로 바뀌었어요")
            case .revoked: return String(localized: "가족 공유가 끝나 무료 버전으로 바뀌었어요")
            }
        }
    }

    static func detail(_ status: EntitlementStatus) -> String? {
        switch status {
        case .unknown, .loading: return nil
        case let .sideload(previewing):
            return previewing
                ? String(localized: "무료 버전에서 보이는 화면을 미리 보고 있어요. 미리보기를 끄면 모든 기능이 다시 열려요.")
                : String(localized: "App Store를 거치지 않은 설치라 모든 Pro 기능이 열려 있어요.")
        case let .pro(grant):
            switch grant.billing {
            case let .gracePeriod(until):
                if let until {
                    return String(localized: "결제에 문제가 있어요. \(until.formatted(date: .abbreviated, time: .omitted))까지 Pro가 유지돼요. 결제 정보를 확인해 주세요.")
                }
                return String(localized: "결제에 문제가 있어요. 결제 정보를 확인해 주세요.")
            case .billingRetry:
                return String(localized: "App Store가 결제를 다시 시도하고 있어요. 그동안 Pro는 계속 쓸 수 있어요.")
            case .active:
                guard grant.source != .lifetime, let expiration = grant.expirationDate else {
                    return String(localized: "한 번 구매로 계속 써요. 고마워요!")
                }
                let date = expiration.formatted(date: .abbreviated, time: .omitted)
                if grant.willAutoRenew == false {
                    return String(localized: "\(date)에 끝나요. 이후에도 서재의 책은 그대로 읽을 수 있어요.")
                }
                return grant.source == .trial
                    ? String(localized: "무료 체험이 \(date)에 끝나면 연간 패스가 시작돼요.")
                    : String(localized: "다음 갱신일: \(date)")
            }
        case .free:
            return String(localized: "이미 서재에 있는 책은 언제나 무료로 읽을 수 있어요.")
        }
    }
}
