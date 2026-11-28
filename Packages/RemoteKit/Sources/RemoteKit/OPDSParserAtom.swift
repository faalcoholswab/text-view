import Foundation

extension OPDSParser {
    private static let atomNamespace = "http://www.w3.org/2005/Atom"
    private static let opdsNamespace = "http://opds-spec.org/2010/catalog"
    private static let openSearchNamespace = "http://a9.com/-/spec/opensearch/1.1/"

    static func parseAtomFeed(_ data: Data, baseURL: URL) throws -> OPDSFeed {
        let root = try SafeXML.parse(data)
        guard root.name == "feed", root.namespace == atomNamespace else {
            throw RemoteLibraryError.invalidResponse
        }
        let feedBase = atomBase(root, parent: baseURL)
        var result = OPDSFeed(kind: .navigation, title: atomText(root.child("title", namespace: atomNamespace)))
        for link in root.children("link", namespace: atomNamespace) {
            guard let href = link.attributes["href"] else { continue }
            let relations = atomRelations(link)
            let linkBase = atomBase(link, parent: feedBase)
            if result.nextURL == nil, relations.contains("next") {
                result.nextURL = resolvedURL(href, baseURL: linkBase)
            }
            if result.search == nil, relations.contains("search") {
                let type = normalizedMediaType(link.attributes["type"] ?? "")
                if type == "application/opensearchdescription+xml", let url = resolvedURL(href, baseURL: linkBase) {
                    result.search = .openSearchDescription(url)
                } else if type == "application/atom+xml", containsOpenSearchTerm(href),
                          let template = absoluteTemplate(href, baseURL: linkBase) {
                    result.search = .template(template)
                }
            }
        }

        let entries = root.children.lazy.filter { $0.name == "entry" && $0.namespace == atomNamespace }
        for entry in entries.prefix(maxEntries) {
            let title = atomText(entry.child("title", namespace: atomNamespace)) ?? untitled
            let summary = atomSummary(entry)
            let links = entry.children("link", namespace: atomNamespace)
            let entryBase = atomBase(entry, parent: feedBase)
            if links.contains(where: { atomRelations($0).contains(where: isAcquisitionRelation) }) {
                result.kind = .acquisition
                result.publications.append(atomPublication(entry, title: title, summary: summary, links: links,
                                                           baseURL: entryBase))
            } else if let url = atomCatalogURL(links, baseURL: entryBase) {
                result.navigation.append(OPDSNavigationEntry(title: title, url: url, summary: summary))
            }
        }
        return result
    }

    public static func parseOpenSearchDescription(_ data: Data, baseURL: URL) throws -> String {
        let root = try SafeXML.parse(data)
        guard root.name == "OpenSearchDescription", root.namespace == openSearchNamespace else {
            throw RemoteLibraryError.invalidResponse
        }
        var fallback: String?
        for link in root.children("Url", namespace: openSearchNamespace) {
            guard let href = link.attributes["template"], containsOpenSearchTerm(href),
                  let template = absoluteTemplate(href, baseURL: baseURL) else { continue }
            switch normalizedMediaType(link.attributes["type"] ?? "") {
            case "application/atom+xml", "application/opds+json": return template
            default:
                if fallback == nil { fallback = template }
            }
        }
        guard let fallback else { throw RemoteLibraryError.invalidResponse }
        return fallback
    }

    private static func atomRelations(_ link: SafeXMLElement) -> [Substring] {
        (link.attributes["rel"] ?? "alternate").split(whereSeparator: \.isWhitespace)
    }

    private static func atomBase(_ element: SafeXMLElement, parent: URL) -> URL {
        element.attributes["xml:base"].flatMap { resolvedURL($0, baseURL: parent) } ?? parent
    }

    private static func atomText(_ element: SafeXMLElement?) -> String? {
        guard let element else { return nil }
        return nonempty(element.text)
    }

    private static func atomSummary(_ entry: SafeXMLElement) -> String? {
        for name in ["summary", "content"] {
            guard let element = entry.child(name, namespace: atomNamespace), element.attributes["src"] == nil else {
                continue
            }
            switch normalizedMediaType(element.attributes["type"] ?? "text") {
            case "text", "text/plain":
                if let summary = plainSummary(element.text) { return summary }
            case "html", "text/html":
                if let summary = plainSummary(element.text, isHTML: true) { return summary }
            default: continue
            }
        }
        return nil
    }

    private static func atomPublication(_ entry: SafeXMLElement, title: String, summary: String?,
                                        links: [SafeXMLElement], baseURL: URL) -> OPDSPublication {
        let identifier = atomText(entry.child("id", namespace: atomNamespace)) ??
            atomText(entry.child("identifier", namespace: "http://purl.org/dc/terms/")) ??
            atomText(entry.child("identifier", namespace: "http://purl.org/dc/elements/1.1/"))
        let authors = entry.children("author", namespace: atomNamespace).compactMap {
            atomText($0.child("name", namespace: atomNamespace))
        }
        var thumbnail: URL?
        var image: URL?
        var acquisitions: [OPDSAcquisition] = []
        for link in links {
            let relations = atomRelations(link)
            guard let href = link.attributes["href"],
                  let url = resolvedURL(href, baseURL: atomBase(link, parent: baseURL)) else { continue }
            if thumbnail == nil, relations.contains("http://opds-spec.org/image/thumbnail") {
                thumbnail = url
            }
            if image == nil, relations.contains("http://opds-spec.org/image") {
                image = url
            }
            if relations.contains(where: isImportableRelation), let type = link.attributes["type"],
               !atomHasNonzeroPrice(link), !atomHasUnsupportedIndirectAcquisition(link),
               let value = acquisition(url: url, type: type, length: atomLength(link.attributes["length"])) {
                acquisitions.append(value)
            }
        }
        return OPDSPublication(identifier: identifier, title: title, authors: authors, summary: summary,
                               thumbnailURL: thumbnail ?? image, acquisitions: preferredAcquisitions(acquisitions))
    }

    private static func atomHasNonzeroPrice(_ link: SafeXMLElement) -> Bool {
        link.children("price", namespace: opdsNamespace).contains {
            guard let amount = Decimal(string: $0.trimmedText, locale: Locale(identifier: "en_US_POSIX")) else {
                return false
            }
            return amount != 0
        }
    }

    private static func atomHasUnsupportedIndirectAcquisition(_ element: SafeXMLElement) -> Bool {
        // SafeXML already limits the depth of this chain.
        element.children("indirectAcquisition", namespace: opdsNamespace).contains { child in
            child.attributes["type"].flatMap(fileExtension(forMediaType:)) == nil ||
                atomHasUnsupportedIndirectAcquisition(child)
        }
    }

    private static func atomLength(_ value: String?) -> UInt64? {
        guard let value = nonempty(value), value.utf8.allSatisfy({ (0x30...0x39).contains($0) }) else { return nil }
        return UInt64(value)
    }

    private static func atomCatalogURL(_ links: [SafeXMLElement], baseURL: URL) -> URL? {
        var inferred: URL?
        for link in links {
            let relations = atomRelations(link)
            let type = link.attributes["type"] ?? ""
            let mediaType = normalizedMediaType(type)
            let isAtom = mediaType == "application/atom+xml"
            if isAtom, type.split(separator: ";").dropFirst().contains(where: isAtomEntryParameter) { continue }
            let isCatalogRelation = relations.contains {
                $0 == "subsection" || $0 == "navigation" || $0 == "http://opds-spec.org/navigation" ||
                    $0 == "featured" || $0 == "http://opds-spec.org/featured" || $0.hasPrefix("http://opds-spec.org/sort/")
            }
            guard isCatalogRelation || ((isAtom || mediaType == "application/opds+json") && !relations.contains("search")),
                  let href = link.attributes["href"],
                  let url = resolvedURL(href, baseURL: atomBase(link, parent: baseURL)) else { continue }
            if isCatalogRelation { return url }
            if inferred == nil { inferred = url }
        }
        return inferred
    }

    private static func isAtomEntryParameter(_ parameter: Substring) -> Bool {
        let pieces = parameter.split(separator: "=", maxSplits: 1)
        return pieces.count == 2 && pieces[0].trimmingCharacters(in: .whitespaces).lowercased() == "type" &&
            pieces[1].trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"")))
            .lowercased() == "entry"
    }
}
