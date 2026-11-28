import OSLog
import WebKit

/// A second barrier behind CSP: only the app's scheme and inline `data:` URLs are allowed,
/// and the imported-font host is only allowed for font resource loads.
@MainActor
enum EPUBContentRules {
    private nonisolated static let identifier = "textview.epub-isolation.v2"
    private nonisolated static let rules = """
    [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^tv-epub:"},"action":{"type":"ignore-previous-rules"}},
     {"trigger":{"url-filter":"^data:"},"action":{"type":"ignore-previous-rules"}},
     {"trigger":{"url-filter":"^tv-epub://\(EPUBUserFontURL.host)/"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^tv-epub://\(EPUBUserFontURL.host)/","resource-type":["font"]},"action":{"type":"ignore-previous-rules"}}]
    """
    private nonisolated static let logger = Logger(subsystem: "com.local.textview", category: "EPUBContentRules")
    private static var compiled: WKContentRuleList?
    private static var compiling: Task<WKContentRuleList?, Never>?

    static func ruleList() async -> WKContentRuleList? {
        if let compiled { return compiled }
        if let compiling { return await compiling.value }
        let task = Task<WKContentRuleList?, Never> { @MainActor in
            guard let store = WKContentRuleListStore.default() else { return nil }
            do {
                return try await store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: rules)
            } catch {
                logger.error("Content rules failed to compile: \(String(describing: error), privacy: .public)")
                return nil
            }
        }
        compiling = task
        let list = await task.value
        compiled = list
        compiling = nil
        return list
    }
}
