import Foundation

public enum GateDecision: Sendable, Hashable {
    case allowed
    case requiresPro(ProFeature)

    public var isAllowed: Bool { self == .allowed }

    public var requiredFeature: ProFeature? {
        if case let .requiresPro(feature) = self { return feature }
        return nil
    }
}

public enum ImportIntent: Sendable, Hashable {
    case newBook
    // The importer matches duplicates by content, not file name.
    case duplicateOfExistingBook
    case replacingExistingBook
    // Import-journal replay is recovery too, not a new import.
    case restoringExistingBook
}

public enum OrganizationItemKind: String, CaseIterable, Sendable, Hashable, Codable {
    case folder, collection, tag
}

public enum RemoteServerCategory: String, CaseIterable, Sendable, Hashable, Codable {
    case webDAV, opds, smb, komga, kavita, cloudDrive

    public var isFreeKind: Bool {
        switch self {
        case .webDAV, .opds: return true
        case .smb, .komga, .kavita, .cloudDrive: return false
        }
    }
}

public enum ProPolicy {
    public static let freeImportExtensions: Set<String> = ["txt", "text", "smi", "epub", "pdf", "html", "htm", "xhtml", "cbz", "zip"]
    public static let proImportExtensions: Set<String> = [
        "cbr", "rar", "cb7", "7z", "md", "markdown", "mobi", "azw3", "azw", "prc", "pdb", "fb2", "docx",
    ]

    // The importer, not the paywall, rejects unsupported extensions.
    public static func tier(forImportExtension name: String) -> ProTier? {
        let ext = normalized(name)
        if freeImportExtensions.contains(ext) { return .free }
        if proImportExtensions.contains(ext) { return .pro }
        return nil
    }

    public static func importDecision(extension name: String, intent: ImportIntent, isPro: Bool) -> GateDecision {
        guard intent == .newBook, !isPro, tier(forImportExtension: name) == .pro else { return .allowed }
        return .requiresPro(.extendedFormats)
    }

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

    public static func canBeginAddingServer(
        existing: [RemoteServerCategory], isPro: Bool, allowance: FreeAllowance = .standard
    ) -> GateDecision {
        addServerDecision(.webDAV, existing: existing, isPro: isPro, allowance: allowance)
    }

    public static func editServerDecision(
        from current: RemoteServerCategory, to proposed: RemoteServerCategory, isPro: Bool
    ) -> GateDecision {
        guard proposed != current, !proposed.isFreeKind, !isPro else { return .allowed }
        return .requiresPro(.unlimitedRemoteServers)
    }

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
