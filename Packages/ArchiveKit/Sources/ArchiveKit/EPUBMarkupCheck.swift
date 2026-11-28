import Foundation

public enum EPUBMarkupCheck {
    /// True when the document parses in strict mode (every element closed, no mismatched/stray
    /// end tags, nothing cut off). DTDs/entities are never expanded. Checks cancellation.
    ///
    /// End tags must repeat the start tag's qualified name byte-for-byte, followed only by XML
    /// whitespace before `>`, and the document needs exactly one root element with only whitespace
    /// outside it. O(n); a document over the metadata tree budget (including scanned attributes and
    /// the attribute/DTD entity name bytes these checks hold), or nested deeper than 256 elements,
    /// is reported as false.
    ///
    /// Also false for a duplicate attribute (same qualified name), an unquoted or valueless
    /// attribute, `<` inside an attribute value, a stray `<`, any declaration other than a single
    /// `<!DOCTYPE` before the root, and a malformed reference (`&` not starting `&name;`, `&#digits;`
    /// or `&#xhex;` naming a legal XML character). A named reference other than `amp lt gt quot apos`
    /// is accepted only when it is one of the 253 XHTML 1.0 entity names (HTML 4 lat1, symbol and
    /// special plus `apos`) and the DOCTYPE public identifier is an XHTML 1.0 (Strict, Transitional,
    /// Frameset), XHTML 1.1 (incl. plus MathML 2.0 [plus SVG 1.1]), XHTML Basic 1.0 or XHTML Mobile
    /// 1.0–1.2 one — WebKit then supplies its built-in XHTML entity set — or when the internal
    /// subset declares that general entity name. All names are compared byte-for-byte.
    public static func isWellFormedXML(_ data: Data) throws -> Bool {
        let budget = MarkupElement.Budget.metadata
        var tokenizer = MarkupTokenizer(
            data: data, rawTextElements: [], strict: true, checksXMLConformance: true, budget: budget
        )
        var openNames: [[UInt8]] = []
        var count = 0, nodes = 0, attributes = 0, textBytes = 0, roots = 0
        do {
            while let token = try tokenizer.next() {
                count += 1
                if count & 0xFFF == 0 { try Task.checkCancellation() }
                switch token {
                case .startTag(let tag):
                    nodes += 1
                    attributes += tag.attributes.count
                    guard nodes <= budget.maxNodes, attributes <= budget.maxAttributes else { return false }
                    if openNames.isEmpty { roots += 1 }
                    if !tag.selfClosing {
                        guard openNames.count < MarkupElement.maxDepth else { return false }
                        openNames.append(tokenizer.lastStartTagNameBytes)
                    }
                case .endTag:
                    guard !tokenizer.sawMalformedEndTag, openNames.last == tokenizer.lastEndTagNameBytes else {
                        return false
                    }
                    openNames.removeLast()
                case .text(let text):
                    nodes += 1
                    textBytes += text.utf8.count
                    guard nodes <= budget.maxNodes, textBytes <= budget.maxTextBytes else { return false }
                    if openNames.isEmpty {
                        let isSpace = text.unicodeScalars.allSatisfy {
                            $0.value == 0x20 || $0.value == 0x09 || $0.value == 0x0A || $0.value == 0x0D
                        }
                        guard isSpace else { return false }
                    }
                }
            }
        } catch is MarkupElement.BudgetExceeded {
            return false
        }
        guard openNames.isEmpty, !tokenizer.reachedTruncatedMarkup,
              tokenizer.conformance?.budgetExceeded != true,
              tokenizer.conformance?.violated != true else {
            return false
        }
        try Task.checkCancellation()
        return roots == 1
    }
}
