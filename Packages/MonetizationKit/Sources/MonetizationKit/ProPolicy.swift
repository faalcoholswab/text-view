import Foundation

/// The outcome of a gate: either the action may proceed or it needs a Pro feature first.
public enum GateDecision: Sendable, Hashable {
    case allowed
    case requiresPro(ProFeature)

    public var isAllowed: Bool { self == .allowed }

    public var requiredFeature: ProFeature? {
        if case let .requiresPro(feature) = self { return feature }
        return nil
    }
}

/// How the app learned about a file it is importing, so only brand-new books are gated.
public enum ImportIntent: Sendable, Hashable {
    /// A file that becomes a new library book.
    case newBook
    /// The file matched a book already in the library (same content), which is reused.
    case duplicateOfExistingBook
    /// Replacing the missing file of an existing book, or relinking its original.
    case replacingExistingBook
    /// Restoring a book from a backup or replaying an interrupted import journal.
    case restoringExistingBook
}

public enum OrganizationItemKind: String, CaseIterable, Sendable, Hashable, Codable {
    case folder, collection, tag
}

/// The remote server families the plan prices differently (app kinds map onto these).
public enum RemoteServerCategory: String, CaseIterable, Sendable, Hashable, Codable {
    case webDAV, opds, smb, komga, kavita, cloudDrive

    /// The free plan's one server may be WebDAV or OPDS.
    public var isFreeKind: Bool {
        switch self {
        case .webDAV, .opds: return true
        case .smb, .komga, .kavita, .cloudDrive: return false
        }
    }
}

/// Pure Free / Pro decisions. `isPro` comes from `ProAccessState.allows(_:)` / `isProActive`.
public enum ProPolicy {
    public static let freeImportExtensions: Set<String> = ["txt", "text", "smi", "epub", "pdf", "html", "htm", "xhtml", "cbz", "zip"]
    public static let proImportExtensions: Set<String> = [
        "cbr", "rar", "cb7", "7z", "md", "markdown", "mobi", "azw3", "azw", "prc", "pdb", "fb2", "docx",
    ]

    /// The tier a file extension imports under; nil for an extension neither list knows (the
    /// importer rejects those on its own).
    public static func tier(forImportExtension name: String) -> ProTier? {
        let ext = normalized(name)
        if freeImportExtensions.contains(ext) { return .free }
        if proImportExtensions.contains(ext) { return .pro }
        return nil
    }

    /// Whether an import may proceed. Only a new book in a Pro-only format is gated; a duplicate,
    /// a replacement, a relink or a restore of an existing book always proceeds.
    public static func importDecision(extension name: String, intent: ImportIntent, isPro: Bool) -> GateDecision {
        guard intent == .newBook, !isPro, tier(forImportExtension: name) == .pro else { return .allowed }
        return .requiresPro(.extendedFormats)
    }

    /// Creating one more folder, collection or tag when `existingCount` already exist.
    public static func creationDecision(
        _ kind: OrganizationItemKind, existingCount: Int, isPro: Bool, allowance: FreeAllowance = .standard
    ) -> GateDecision {
        guard !isPro, existingCount >= limit(for: kind, allowance: allowance) else { return .allowed }
        return .requiresPro(.unlimitedOrganization)
    }

    public static func limit(for kind: OrganizationItemKind, allowance: FreeAllowance = .standard) -> Int {
        switch kind {
        case .folder: return allowance.folders
        case .collection: return allowance.collections
        case .tag: return allowance.tags
        }
    }

    /// Adding a new server of `category` next to `existing` ones. Existing servers are never
    /// affected: they stay browsable whatever their kind or number.
    public static func addServerDecision(
        _ category: RemoteServerCategory, existing: [RemoteServerCategory], isPro: Bool,
        allowance: FreeAllowance = .standard
    ) -> GateDecision {
        guard !isPro else { return .allowed }
        guard category.isFreeKind, existing.count < allowance.remoteServers else {
            return .requiresPro(.unlimitedRemoteServers)
        }
        return .allowed
    }

    /// Whether the "add server" entry point is open at all (some free kind still fits).
    public static func canBeginAddingServer(
        existing: [RemoteServerCategory], isPro: Bool, allowance: FreeAllowance = .standard
    ) -> GateDecision {
        addServerDecision(.webDAV, existing: existing, isPro: isPro, allowance: allowance)
    }

    /// Editing an existing server never changes how many there are: keeping its kind or switching
    /// to a free kind is always allowed; switching to a Pro-only kind needs Pro.
    public static func editServerDecision(
        from current: RemoteServerCategory, to proposed: RemoteServerCategory, isPro: Bool
    ) -> GateDecision {
        guard proposed != current, !proposed.isFreeKind, !isPro else { return .allowed }
        return .requiresPro(.unlimitedRemoteServers)
    }

    /// Changing a setting: turning a Pro option off (or keeping a value) is always allowed;
    /// switching it to a Pro value needs `feature`.
    public static func settingDecision(
        _ feature: ProFeature, enablesProValue: Bool, isPro: Bool
    ) -> GateDecision {
        guard enablesProValue, !isPro else { return .allowed }
        return .requiresPro(feature)
    }

    private static func normalized(_ name: String) -> String {
        var ext = name.lowercased()
        if ext.hasPrefix(".") { ext.removeFirst() }
        if let dot = ext.lastIndex(of: ".") { ext = String(ext[ext.index(after: dot)...]) }
        return ext
    }
}
