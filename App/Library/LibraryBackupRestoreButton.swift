import DesignSystem
import SwiftUI

@MainActor
struct LibraryBackupRestoreButton: View {
    let library: LibrarySession
    let backupDate: Date
    @State private var confirmsRestore = false

    var body: some View {
        Button("업데이트 전 백업으로 되돌리기") { confirmsRestore = true }
            .frame(minHeight: ReadingSpacing.minTouchTarget)
            .alert("업데이트 전 백업으로 되돌릴까요?", isPresented: $confirmsRestore) {
                Button("되돌리기", role: .destructive) {
                    Task { await library.restoreBackupMadeBeforeUpdate() }
                }
                Button("취소", role: .cancel) {}
            } message: {
                Text("\(backupDate.formatted(date: .long, time: .shortened))에 만든 백업이에요. 그 뒤에 바뀐 읽던 위치, 책갈피, 메모, 분류는 되돌아가요. 책 파일은 지우지 않고, 지금 저장소도 따로 보관해요. 백업 뒤에 추가한 책은 서재에서 복구할 수 있어요.")
            }
    }
}
