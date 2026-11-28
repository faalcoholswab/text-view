import Foundation

extension OPDSParser {
    static func parseJSONFeed(_ data: Data, baseURL: URL) throws -> OPDSFeed {
        guard let catalog = try? JSONDecoder().decode(JSONFields.self, from: data),
              catalog.array(.navigation) != nil || catalog.array(.publications) != nil || catalog.array(.groups) != nil
        else { throw RemoteLibraryError.invalidResponse }

        var result = OPDSFeed(kind: .navigation, title: nonempty(catalog.object(.metadata)?.string(.title)))
        forEachObject(in: catalog.array(.links)) { link in
            guard let href = link.string(.href) else { return }
            let relations = link.relations
            if result.nextURL == nil, relations.contains("next"), link.value(Bool.self, .templated) != true {
                result.nextURL = resolvedURL(href, baseURL: baseURL)
            }
            if result.search == nil, relations.contains("search"), link.value(Bool.self, .templated) == true,
               let template = absoluteTemplate(href, baseURL: baseURL) {
                result.search = .template(template)
            }
        }

        var remaining = maxEntries
        var hasPublicationCollection = false
        func appendEntries(_ section: JSONFields) {
            forEachObject(in: section.array(.navigation), remaining: &remaining) { entry in
                guard let href = entry.string(.href), entry.value(Bool.self, .templated) != true,
                      let url = resolvedURL(href, baseURL: baseURL) else { return }
                result.navigation.append(OPDSNavigationEntry(title: nonempty(entry.string(.title)) ?? untitled,
                                                            url: url, summary: plainSummary(entry.string(.description))))
            }
            let publications = section.array(.publications)
            hasPublicationCollection = hasPublicationCollection || publications != nil
            forEachObject(in: publications, remaining: &remaining) { entry in
                if let publication = jsonPublication(entry, baseURL: baseURL) {
                    result.publications.append(publication)
                }
            }
        }
        appendEntries(catalog)
        var groups = catalog.array(.groups)
        while remaining > 0, let group = groups?.nextObjectDecoder() {
            if let fields = try? JSONFields(from: group) { appendEntries(fields) }
        }
        if !result.publications.isEmpty || (result.navigation.isEmpty && hasPublicationCollection) {
            result.kind = .acquisition
        }
        return result
    }

    private static func jsonPublication(_ entry: JSONFields, baseURL: URL) -> OPDSPublication? {
        guard let metadata = entry.object(.metadata) else { return nil }
        var acquisitions: [OPDSAcquisition] = []
        forEachObject(in: entry.array(.links)) { link in
            guard link.relations.contains(where: { isImportableRelation($0[...]) }),
                  link.value(Bool.self, .templated) != true, let type = link.string(.type), !jsonIsRestricted(link),
                  let href = link.string(.href), let url = resolvedURL(href, baseURL: baseURL),
                  let value = acquisition(url: url, type: type, length: link.value(UInt64.self, .length))
            else { return }
            acquisitions.append(value)
        }
        var firstImage: URL?
        var smallest: (url: URL, area: Double)?
        forEachObject(in: entry.array(.images)) { image in
            guard let href = image.string(.href), image.value(Bool.self, .templated) != true,
                  let url = resolvedURL(href, baseURL: baseURL) else { return }
            if firstImage == nil { firstImage = url }
            let width = image.value(UInt64.self, .width).flatMap { $0 > 0 ? $0 : nil }
            let height = image.value(UInt64.self, .height).flatMap { $0 > 0 ? $0 : nil }
            if let w = width ?? height, let h = height ?? width {
                let area = Double(w) * Double(h)
                if smallest.map({ area < $0.area }) ?? true { smallest = (url, area) }
            }
        }
        return OPDSPublication(identifier: nonempty(metadata.string(.identifier)),
                               title: nonempty(metadata.string(.title)) ?? untitled, authors: jsonAuthors(metadata),
                               summary: plainSummary(metadata.string(.description), isHTML: true),
                               thumbnailURL: smallest?.url ?? firstImage, acquisitions: preferredAcquisitions(acquisitions))
    }

    private static func jsonIsRestricted(_ link: JSONFields) -> Bool {
        guard let properties = link.object(.properties) else { return false }
        if properties.contains(.encrypted) { return true }
        if let amount = properties.object(.price)?.value(Decimal.self, .value), amount != 0 { return true }

        // Indirect types can disqualify the link, but never make the outer format importable.
        var levels: [UnkeyedDecodingContainer] = []
        if let object = properties.object(.indirectAcquisition) {
            if isDRMType(object.string(.type)) { return true }
            if let children = object.array(.child) { levels.append(children) }
        } else if let array = properties.array(.indirectAcquisition) {
            levels.append(array)
        }
        while var level = levels.popLast() {
            guard let decoder = level.nextObjectDecoder() else { continue }
            if !level.isAtEnd { levels.append(level) }
            guard let node = try? JSONFields(from: decoder) else { continue }
            if isDRMType(node.string(.type)) { return true }
            if let children = node.array(.child) { levels.append(children) }
        }
        return false
    }

    private static func isDRMType(_ type: String?) -> Bool {
        guard let type else { return false }
        let mediaType = normalizedMediaType(type)
        return mediaType.hasPrefix("application/vnd.readium.lcp.") || mediaType == "application/pdf+lcp" ||
            mediaType == "application/vnd.adobe.adept+xml"
    }

    private static func jsonAuthors(_ metadata: JSONFields) -> [String] {
        if let name = nonempty(metadata.string(.author) ?? metadata.object(.author)?.string(.name)) { return [name] }
        var authors: [String] = []
        var array = metadata.array(.author)
        while let author = array?.nextObjectDecoder() {
            let name = (try? author.singleValueContainer().decode(String.self)) ??
                (try? JSONFields(from: author).string(.name))
            if let name = nonempty(name) { authors.append(name) }
        }
        return authors
    }

    private static func forEachObject(in array: UnkeyedDecodingContainer?, _ body: (JSONFields) -> Void) {
        var remaining = Int.max
        forEachObject(in: array, remaining: &remaining, body)
    }

    private static func forEachObject(in array: UnkeyedDecodingContainer?, remaining: inout Int,
                                      _ body: (JSONFields) -> Void) {
        var array = array
        while remaining > 0, let element = array?.nextObjectDecoder() {
            remaining -= 1
            if let fields = try? JSONFields(from: element) { body(fields) }
        }
    }
}

private struct JSONFields: Decodable {
    enum Key: String, CodingKey {
        case metadata, title, links, navigation, publications, groups, rel, href, type, templated, length
        case author, name, description, identifier, images, width, height
        case properties, encrypted, price, value, indirectAcquisition, child
    }

    private let fields: KeyedDecodingContainer<Key>

    init(from decoder: Decoder) throws {
        fields = try decoder.container(keyedBy: Key.self)
    }

    func value<T: Decodable>(_ type: T.Type, _ key: Key) -> T? { try? fields.decode(type, forKey: key) }
    func contains(_ key: Key) -> Bool { fields.contains(key) }
    func string(_ key: Key) -> String? { value(String.self, key) }
    func object(_ key: Key) -> Self? { value(Self.self, key) }
    func array(_ key: Key) -> UnkeyedDecodingContainer? { try? fields.nestedUnkeyedContainer(forKey: key) }

    var relations: [String] {
        if let relation = string(.rel) { return [relation] }
        return value([String].self, .rel) ?? []
    }
}

private extension UnkeyedDecodingContainer {
    mutating func nextObjectDecoder() -> Decoder? { isAtEnd ? nil : try? superDecoder() }
}
