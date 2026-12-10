# Text View

iPhone·iPad(iOS 17+)용 로컬 문서·전자책·만화 뷰어 앱입니다.

## 지원 형식 및 주요 기능

- **텍스트**: `.txt`, `.text`, `.smi`, `.md`, `.markdown` (UTF-8 / UTF-16·32 / EUC-KR·CP949 자동 판별, 대용량 스트리밍, 본문 검색, TTS 낭독)
- **만화**: `.cbz`, `.zip` (스트리밍 읽기, 좌→우 / 우→좌 / 세로 보기, 화면 맞춤, 핀치 줌)
- **PDF**: `PDFKit` 기반 뷰어, 목차, 본문 검색
- **EPUB / HTML**: DRM 없는 EPUB 2/3(원본 서식·삽화 표시 및 확대 / 글자만 보기 전환, 목차, 본문 검색, 표지 섬네일, 오프라인 샌드박스), 로컬 `.html`/`.htm`
- **전송 및 원격 서재**: 포그라운드 Wi-Fi 전송(일회성 PIN), WebDAV / OPDS 1.2·2.0 탐색·다운로드 및 WebDAV 백업·복원
- **기타**: 읽기 위치·책갈피, 로컬 읽기 통계, Face ID / Touch ID·PIN 앱 잠금, iOS 내장 글꼴 선택, 하드웨어 키보드 페이지 넘김

## 프로젝트 구조

- `project.yml`: XcodeGen 프로젝트 정의 (단일 iOS 앱 타깃, iOS 17.0+)
- `App/`: SwiftUI 앱 소스
- `Packages/`: 로컬 Swift 패키지 8개 (`ReaderCore`, `TextEngine`, `ArchiveKit`, `RemoteKit`, `TransferKit`, `DesignSystem`, `ReaderAIKit`, `MonetizationKit`)
- `.github/workflows/build-ios.yml`: `macos-15-intel` 무서명 iOS IPA 빌드 및 검증
- `.github/workflows/test-linux.yml`: 로컬 패키지 8개와 `Tests/RemoteStreamingIntegration`을 포함한 SwiftPM 테스트 대상 9개(Linux / macOS)

## GitHub Actions 빌드

빌드와 패키지 테스트는 `workflow_dispatch`로 수동 실행합니다.

1. 저장소의 **Actions → Build unsigned iOS IPA → Run workflow**를 실행합니다.
2. 완료 후 **Artifacts → TextView-unsigned** ZIP을 내려받아 압축을 풀면 `TextView-unsigned.ipa`를 얻을 수 있습니다.
3. 버전 태그(`v0.1.0-buildN`)를 올려도 빌드는 다시 돌지 않습니다. 같은 커밋의 브랜치 빌드 결과물을 쓰면 됩니다.

## 변경 올리는 순서

앱 코드(`App/`)는 iOS 빌드에서만 컴파일되므로, main에 바로 올리면 빌드가 깨진 뒤에야 알 수 있습니다.

1. 새 브랜치에 커밋하고 PR을 엽니다. **Actions**에서 해당 브랜치의 **Build unsigned iOS IPA**와 **Swift package tests**를 수동 실행합니다.
2. 두 검사가 모두 통과한 뒤 main에 합칩니다.
3. 저장소 **Settings → Rules(또는 Branches)** 에서 main 보호 규칙을 켜고 `build`, `swift-test`, `swift-test-darwin` 검사를 필수로 지정하면, 검사가 실패한 변경은 main에 합칠 수 없습니다.
