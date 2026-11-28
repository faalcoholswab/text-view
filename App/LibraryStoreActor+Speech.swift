import Foundation
import SwiftData

extension LibraryStoreActor {
    func setSpeechVoice(_ voiceID: String?, for bookID: UUID) throws {
        var descriptor = FetchDescriptor<BookRecord>(predicate: #Predicate { $0.bookID == bookID })
        descriptor.fetchLimit = 1
        guard let book = try modelContext.fetch(descriptor).first else { throw LibraryStoreError.bookNotFound }
        guard book.customVoiceID != voiceID else { return }
        book.customVoiceID = voiceID
        do { try modelContext.save() }
        catch {
            modelContext.rollback()
            throw error
        }
    }
}
