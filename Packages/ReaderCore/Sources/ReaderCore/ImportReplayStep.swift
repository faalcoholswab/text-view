import Foundation

public enum ImportReplayStep: Equatable, Sendable {
    case discard, checkInstalled, indexInstalled, install, conflict

    public init(
        journalPath: String, replacesMissing: Bool, recordPath: String?, recordFileMissing: () throws -> Bool,
        destinationExists: Bool, candidateExists: () throws -> Bool
    ) rethrows {
        if try Self.lostToInstalledReplacement(
            journalPath: journalPath, replacesMissing: replacesMissing,
            recordPath: recordPath, recordFileMissing: recordFileMissing, candidateExists: candidateExists
        ) {
            self = .conflict
            return
        }
        let needsIndex = recordPath == nil ? !replacesMissing : replacesMissing
        if destinationExists {
            self = needsIndex ? .indexInstalled : .checkInstalled
        } else {
            self = try needsIndex && candidateExists() ? .install : .discard
        }
    }

    // Another import filled the missing book under another extension, so this journal holds the only copy of its file.
    public static func lostToInstalledReplacement(
        journalPath: String, replacesMissing: Bool, recordPath: String?, recordFileMissing: () throws -> Bool,
        candidateExists: () throws -> Bool
    ) rethrows -> Bool {
        guard replacesMissing, let recordPath, recordPath != journalPath, try !recordFileMissing() else { return false }
        return try candidateExists()
    }
}
