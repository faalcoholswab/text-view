import Foundation

/// What recovery of an interrupted vault move does with one journaled book before retiring its entry.
public enum VaultTransferRecoveryStep: Equatable, Sendable {
    /// Neither location holds the file, so nothing is left to move.
    case retire
    /// The file is where the record says; only its protection needs settling.
    case protect
    /// Only the other location holds the file.
    case moveIntoPlace
    /// A vault book also has a byte-identical public copy, which can go without losing anything.
    case removeExposedCopy
    /// A vault book also has a different public copy; the entry stays so opening remains blocked.
    case keepPending

    /// `alternateDuplicatesFile` is probed only for a vault book whose file exists at both locations.
    public init(
        inVault: Bool, fileExists: Bool, alternateExists: Bool, alternateDuplicatesFile: () throws -> Bool
    ) rethrows {
        switch (fileExists, alternateExists) {
        case (false, false): self = .retire
        case (false, true): self = .moveIntoPlace
        case (true, false): self = .protect
        case (true, true) where !inVault: self = .protect
        case (true, true): self = try alternateDuplicatesFile() ? .removeExposedCopy : .keepPending
        }
    }
}
