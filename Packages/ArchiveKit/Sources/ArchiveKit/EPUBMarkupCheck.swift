import Foundation

public enum EPUBMarkupCheck {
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
