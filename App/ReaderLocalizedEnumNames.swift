import Foundation
import ReaderCore

extension BackTapSensitivity {
    var localizedName: String {
        switch self {
        case .low: return String(localized: "낮음")
        case .medium: return String(localized: "보통")
        case .high: return String(localized: "높음")
        }
    }
}

extension ComicReadingDirection {
    var localizedName: String {
        switch self {
        case .leftToRight: return String(localized: "왼쪽에서 오른쪽으로")
        case .rightToLeft: return String(localized: "오른쪽부터 읽기")
        case .vertical: return String(localized: "세로 스크롤 (웹툰)")
        }
    }
}

extension ComicFitMode {
    var localizedName: String {
        switch self {
        case .fitWidth: return String(localized: "폭 맞춤")
        case .fitScreen: return String(localized: "화면 맞춤")
        case .original: return String(localized: "원본 크기")
        }
    }
}

extension ComicSpreadMode {
    var localizedName: String {
        switch self {
        case .single: return String(localized: "한 쪽")
        case .automatic: return String(localized: "가로 화면에서 두 쪽")
        case .twoPage: return String(localized: "항상 두 쪽")
        }
    }
}

extension ComicMarginCropMode {
    var localizedName: String {
        switch self {
        case .off: return String(localized: "끄기")
        case .automatic: return String(localized: "자동")
        case .aggressive: return String(localized: "강하게")
        }
    }
}

extension ViewerSettings.Text.WritingDirection {
    var localizedName: String {
        switch self {
        case .horizontal: return String(localized: "가로쓰기")
        case .vertical: return String(localized: "세로쓰기")
        }
    }
}

extension ViewerSettings.PDF.DisplayMode {
    var localizedName: String {
        switch self {
        case .singleContinuous: return String(localized: "한 쪽 연속")
        case .singlePage: return String(localized: "한 쪽씩")
        case .twoUpContinuous: return String(localized: "두 쪽 연속")
        case .twoUp: return String(localized: "두 쪽씩")
        }
    }
}

extension ViewerSettings.PDF.FitMode {
    var localizedName: String {
        switch self {
        case .fitWidth: return String(localized: "폭 맞춤")
        case .fitPage: return String(localized: "화면 맞춤")
        }
    }
}

extension ViewerSettings.EPUBDarkImageMode {
    var localizedName: String {
        switch self {
        case .original: return String(localized: "원본")
        case .dimmed: return String(localized: "이미지 밝기 낮추기")
        case .invertDiagrams: return String(localized: "도표 반전")
        }
    }
}

extension BookCloudAssetState {
    var localizedName: String {
        switch self {
        case .localOnly: return String(localized: "이 기기에만 있음")
        case .inCloudNotDownloaded: return String(localized: "iCloud에 있음 (내려받지 않음)")
        case .downloading: return String(localized: "내려받는 중")
        case .downloaded: return String(localized: "iCloud와 이 기기에 있음")
        case .uploading: return String(localized: "iCloud에 올리는 중")
        }
    }
}
