import Foundation
import SwiftUI

struct OpenSourceLicensesView: View {
    var body: some View {
        List {
            Section("압축 파일 지원") {
                Text(verbatim: "libarchive 3.8.7 · BSD-2-Clause\nzlib 1.3.2 · Zlib\nbzip2 1.0.8 · bzip2 License\nliblzma (XZ Utils 5.8.3) · 0BSD\nLZ4 1.10.0 · BSD-2-Clause\nZstandard 1.5.7 · BSD-3-Clause")
                Link("XCFramework 빌드와 소스 버전", destination: Self.archiveBuild)
                Link("libarchive 원본 소스와 라이선스", destination: Self.archiveSource)
            }
            Section("SMB 원격 서재") {
                Text("AMSMB2 4.0.3의 Swift 소스는 MIT 라이선스이며, libsmb2를 포함한 AMSMB2 프레임워크는 LGPL 2.1로 배포돼요. libsmb2 자체는 LGPL 2.1 또는 그 이후 버전을 적용할 수 있어요.")
                Text("앱은 AMSMB2 프레임워크에 동적으로 링크해요. LGPL 2.1 제6조에 따라 사용자는 개인 사용을 위해 라이브러리를 수정하고 호환 버전으로 교체하거나 다시 링크할 수 있어요. 이러한 변경을 디버깅하기 위한 역공학도 허용돼요.")
                Link("AMSMB2 4.0.3 소스와 빌드 설정", destination: Self.smbSource)
                Link("번들에 포함된 정확한 libsmb2 소스", destination: Self.smbCLibrary)
                NavigationLink("LGPL 2.1 전문") {
                    LicenseTextView(title: "LGPL 2.1 전문", resource: "LGPL-2.1")
                }
            }
            Section {
                NavigationLink("저작권 및 라이선스 전문") {
                    LicenseTextView(title: "저작권 및 라이선스 전문", resource: "ThirdPartyNotices")
                }
            }
        }
        .navigationTitle("오픈소스 라이선스")
        .navigationBarTitleDisplayMode(.inline)
    }

    private static let archiveBuild = URL(string: "https://github.com/matteo-pacini/libarchive-for-swift/tree/v1.0.0")!
    private static let archiveSource = URL(string: "https://github.com/libarchive/libarchive/tree/v3.8.7")!
    private static let smbSource = URL(string: "https://github.com/amosavian/AMSMB2/tree/4.0.3")!
    private static let smbCLibrary = URL(string: "https://github.com/sahlberg/libsmb2/tree/aff9fa6ba9f41cfd3c15d184554601ec3f6d8d03")!
}

private struct LicenseTextView: View {
    let title: LocalizedStringKey
    let resource: String

    var body: some View {
        ScrollView {
            if let url = Bundle.main.url(forResource: resource, withExtension: "txt"),
               let notice = try? String(contentsOf: url, encoding: .utf8) {
                Text(verbatim: notice)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            } else {
                Text("라이선스 문서를 열 수 없어요.")
                    .padding()
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}
