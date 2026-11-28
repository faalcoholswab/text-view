import Foundation

/// Renders a subset of Mermaid to a self-contained, script-free SVG, entirely offline.
///
/// Supported: `flowchart` / `graph` (TB, TD, BT, LR, RL; node shapes `[ ]`, `( )`, `([ ])`,
/// `[[ ]]`, `[( )]`, `(( ))`, `{ }`, `{{ }}`, `> ]`, `[/ /]`; edges `-->`, `---`, `-.->`, `==>`,
/// `<-->` with `|label|` or `-- label -->`; chains and `&`), `sequenceDiagram` (participants,
/// actors, `as` aliases, messages `->>`, `-->>`, `->`, `-->`, `-x`, `--x`, `-)`, `--)`, notes,
/// `loop` / `alt` / `else` / `opt` / `par` / `and` / `critical` / `break` / `rect` frames,
/// `autonumber`) and `stateDiagram` / `stateDiagram-v2` (`[*]`, transitions with labels,
/// `state "…" as X`, descriptions, `<<choice>>`, `<<fork>>`, `<<join>>`, `direction`). Styling
/// lines (`classDef`, `class`, `style`, `linkStyle`) are ignored and `click` is never honoured.
/// Anything else — subgraphs, composite states, notes in state diagrams, other diagram types —
/// returns nil so the caller shows the source as a code block.
public enum MermaidRenderer {
    static let maxSourceBytes = 64 * 1_024
    static let maxNodes = 200
    static let maxEdges = 400
    static let maxLabelCharacters = 300

    /// SVG markup, or nil when the source uses syntax this renderer does not support.
    /// `diagramIndex` keeps the SVG's ids unique within one document.
    public static func render(_ source: String, diagramIndex: Int) -> String? {
        guard source.utf8.count <= maxSourceBytes else { return nil }
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("%%") }
        guard let header = lines.first else { return nil }
        let keyword = header.split(separator: " ").first.map(String.init) ?? ""
        let body = Array(lines.dropFirst())
        switch keyword {
        case "flowchart", "graph":
            let direction = header.split(separator: " ").dropFirst().first.map { String($0).uppercased() } ?? "TB"
            guard let graph = MermaidFlowchartParser.parse(body, direction: direction) else { return nil }
            return MermaidLayout.svg(graph, index: diagramIndex)
        case "stateDiagram", "stateDiagram-v2":
            guard let graph = MermaidStateParser.parse(body) else { return nil }
            return MermaidLayout.svg(graph, index: diagramIndex)
        case "sequenceDiagram":
            guard let diagram = MermaidSequenceParser.parse(body) else { return nil }
            return MermaidSequenceLayout.svg(diagram, index: diagramIndex)
        default:
            return nil
        }
    }

    /// Label lines: quotes dropped, `<br>` variants split, length bounded.
    static func labelLines(_ raw: String) -> [String]? {
        var text = raw.trimmingCharacters(in: .whitespaces)
        if text.count >= 2, text.first == "\"", text.last == "\"" { text = String(text.dropFirst().dropLast()) }
        guard text.count <= maxLabelCharacters else { return nil }
        for tag in ["<br/>", "<br />", "<BR/>", "<BR>", "<br>"] { text = text.replacingOccurrences(of: tag, with: "\n") }
        text = text.replacingOccurrences(of: "#quot;", with: "\"").replacingOccurrences(of: "#35;", with: "#")
        return text.split(separator: "\n", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// Estimated rendered width at `fontSize`: wide (CJK, Hangul, kana) characters take a full em.
    static func textWidth(_ text: String, fontSize: Double) -> Double {
        var width = 0.0
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x1100...0x115F, 0x2E80...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60,
                 0x1F300...0x1FAFF:
                width += fontSize
            case 0x20: width += fontSize * 0.3
            default: width += fontSize * 0.58
            }
        }
        return width
    }
}

// MARK: Graph model (flowchart and state diagrams)

struct MermaidGraph {
    enum Shape { case rect, round, stadium, subroutine, cylinder, circle, doubleCircle, diamond, hexagon, asymmetric,
                      parallelogram, start, end, bar }
    struct Node {
        let id: String
        var lines: [String]
        var shape: Shape
    }
    struct Edge {
        let from: Int
        let to: Int
        var label: [String]
        var dotted: Bool
        var thick: Bool
        var arrowStart: Bool
        var arrowEnd: Bool
    }

    /// TB, BT, LR or RL.
    var direction: String
    private(set) var nodes: [Node] = []
    private(set) var edges: [Edge] = []
    private var indexByID: [String: Int] = [:]

    init(direction: String) {
        self.direction = ["TD": "TB", "TB": "TB", "BT": "BT", "LR": "LR", "RL": "RL"][direction] ?? "TB"
    }

    /// The node with `id`, created with `lines` / `shape` when new; a later definition updates it.
    mutating func node(_ id: String, lines: [String]?, shape: Shape?) -> Int? {
        if let existing = indexByID[id] {
            if let lines { nodes[existing].lines = lines }
            if let shape { nodes[existing].shape = shape }
            return existing
        }
        guard nodes.count < MermaidRenderer.maxNodes else { return nil }
        nodes.append(Node(id: id, lines: lines ?? [id], shape: shape ?? .rect))
        indexByID[id] = nodes.count - 1
        return nodes.count - 1
    }

    mutating func addEdge(_ edge: Edge) -> Bool {
        guard edges.count < MermaidRenderer.maxEdges else { return false }
        edges.append(edge)
        return true
    }
}

enum MermaidFlowchartParser {
    private struct EdgeStyle {
        var label: [String] = []
        var dotted = false
        var thick = false
        var arrowStart = false
        var arrowEnd = false
    }

    static func parse(_ lines: [String], direction: String) -> MermaidGraph? {
        var graph = MermaidGraph(direction: direction)
        for line in lines {
            for statement in line.split(separator: ";").map({ $0.trimmingCharacters(in: .whitespaces) }) where !statement.isEmpty {
                let keyword = statement.split(separator: " ").first.map(String.init) ?? ""
                if ["classDef", "class", "style", "linkStyle", "click"].contains(keyword) { continue }
                if ["subgraph", "end", "direction"].contains(keyword) { return nil }
                guard parseChain(Array(statement.unicodeScalars), into: &graph) else { return nil }
            }
        }
        return graph.nodes.isEmpty ? nil : graph
    }

    /// `A[x] --> B & C -- y --> D`.
    private static func parseChain(_ s: [Unicode.Scalar], into graph: inout MermaidGraph) -> Bool {
        var index = 0
        func skipSpace() { while index < s.count, s[index] == " " || s[index] == "\t" { index += 1 } }
        func nodeGroup() -> [Int]? {
            var group: [Int] = []
            while true {
                guard group.count < MermaidRenderer.maxNodes else { return nil }
                skipSpace()
                guard let node = parseNode(s, at: &index, into: &graph) else { return nil }
                group.append(node)
                skipSpace()
                guard index < s.count, s[index] == "&" else { return group }
                index += 1
            }
        }
        guard var previous = nodeGroup() else { return false }
        while true {
            skipSpace()
            if index >= s.count { return true }
            guard let style = parseEdge(s, at: &index) else { return false }
            guard let next = nodeGroup() else { return false }
            for from in previous {
                for to in next {
                    guard graph.addEdge(MermaidGraph.Edge(
                        from: from, to: to, label: style.label, dotted: style.dotted, thick: style.thick,
                        arrowStart: style.arrowStart, arrowEnd: style.arrowEnd
                    )) else { return false }
                }
            }
            previous = next
        }
    }

    private static func isIDCharacter(_ c: Unicode.Scalar) -> Bool {
        c == "_" || ("a"..."z").contains(c) || ("A"..."Z").contains(c) || ("0"..."9").contains(c)
            || (c.value > 0x7F && (c.properties.isAlphabetic || c.properties.numericType != nil))
    }

    private struct NodeShape: Sendable {
        let open: [Unicode.Scalar]
        let close: [[Unicode.Scalar]]
        let shape: MermaidGraph.Shape

        init(_ open: String, _ close: [String], _ shape: MermaidGraph.Shape) {
            self.open = Array(open.unicodeScalars)
            self.close = close.map { Array($0.unicodeScalars) }
            self.shape = shape
        }
    }

    private static let shapes: [NodeShape] = [
        NodeShape("(((", [")))"], .doubleCircle), NodeShape("((", ["))"], .circle),
        NodeShape("([", ["])"], .stadium), NodeShape("[[", ["]]"], .subroutine),
        NodeShape("[(", [")]"], .cylinder), NodeShape("{{", ["}}"], .hexagon),
        NodeShape("[/", ["/]", "\\]"], .parallelogram), NodeShape("[\\", ["\\]", "/]"], .parallelogram),
        NodeShape("[", ["]"], .rect), NodeShape("(", [")"], .round),
        NodeShape("{", ["}"], .diamond), NodeShape(">", ["]"], .asymmetric),
    ]

    private static func matches(_ needle: [Unicode.Scalar], in s: [Unicode.Scalar], at index: Int) -> Bool {
        guard index + needle.count <= s.count else { return false }
        for offset in 0..<needle.count where s[index + offset] != needle[offset] { return false }
        return true
    }

    private static func parseNode(_ s: [Unicode.Scalar], at index: inout Int, into graph: inout MermaidGraph) -> Int? {
        let start = index
        while index < s.count, isIDCharacter(s[index]) { index += 1 }
        guard index > start else { return nil }
        let id = String(String.UnicodeScalarView(s[start..<index]))
        var lines: [String]?
        var shape: MermaidGraph.Shape?
        for candidate in shapes where matches(candidate.open, in: s, at: index) {
            let labelStart = index + candidate.open.count
            var position = labelStart
            // A quoted label may hold the closing characters.
            if position < s.count, s[position] == "\"" {
                position += 1
                while position < s.count, s[position] != "\"" { position += 1 }
                position += 1
            }
            var found: (Int, Int)?
            while position < s.count, found == nil {
                for closeScalars in candidate.close {
                    if matches(closeScalars, in: s, at: position) {
                        found = (position, closeScalars.count)
                        break
                    }
                }
                if found == nil { position += 1 }
            }
            guard let (end, length) = found,
                  let parsed = MermaidRenderer.labelLines(String(String.UnicodeScalarView(s[labelStart..<end]))) else { return nil }
            lines = parsed
            shape = candidate.shape
            index = end + length
            break
        }
        // `:::className` suffixes only style the node.
        if index + 2 < s.count, s[index] == ":", s[index + 1] == ":", s[index + 2] == ":" {
            index += 3
            while index < s.count, isIDCharacter(s[index]) || s[index] == "-" { index += 1 }
        }
        return graph.node(id, lines: lines, shape: shape)
    }

    private static func isLinkCharacter(_ c: Unicode.Scalar) -> Bool { c == "-" || c == "." || c == "=" }

    /// An edge operator, with its label (`|text|` after it, or `-- text -->` around it).
    private static func parseEdge(_ s: [Unicode.Scalar], at index: inout Int) -> EdgeStyle? {
        var style = EdgeStyle()
        if index < s.count, s[index] == "<" || s[index] == "x" || s[index] == "o",
           index + 1 < s.count, isLinkCharacter(s[index + 1]) {
            style.arrowStart = s[index] == "<"
            index += 1
        }
        let start = index
        while index < s.count, isLinkCharacter(s[index]) { index += 1 }
        let opening = String(String.UnicodeScalarView(s[start..<index]))
        guard opening.count >= 2 || opening == "." else { return nil }
        style.dotted = opening.contains(".")
        style.thick = opening.contains("=")
        if index < s.count, s[index] == ">" || s[index] == "x" || s[index] == "o",
           index + 1 >= s.count || !isIDCharacter(s[index + 1]) || s[index] == ">" {
            style.arrowEnd = true
            index += 1
        } else if index < s.count, s[index] == " ", opening == "--" || opening == "==" || opening == "-." {
            // `-- text -->`: the text runs to the closing operator.
            var end = index
            while end < s.count {
                if isLinkCharacter(s[end]), end + 1 < s.count, isLinkCharacter(s[end + 1]) || s[end + 1] == ">" { break }
                end += 1
            }
            guard end < s.count, let label = MermaidRenderer.labelLines(String(String.UnicodeScalarView(s[index..<end]))) else {
                return nil
            }
            style.label = label
            index = end
            while index < s.count, isLinkCharacter(s[index]) { index += 1 }
            if index < s.count, s[index] == ">" || s[index] == "x" || s[index] == "o" {
                style.arrowEnd = true
                index += 1
            }
            if opening == "-." { style.dotted = true }
            return style
        }
        while index < s.count, s[index] == " " { index += 1 }
        if index < s.count, s[index] == "|" {
            guard let close = s[(index + 1)...].firstIndex(of: "|"),
                  let label = MermaidRenderer.labelLines(String(String.UnicodeScalarView(s[(index + 1)..<close]))) else { return nil }
            style.label = label
            index = close + 1
        }
        return style
    }
}

enum MermaidStateParser {
    static func parse(_ lines: [String]) -> MermaidGraph? {
        var graph = MermaidGraph(direction: "TB")
        var descriptions: [String: [String]] = [:]
        for line in lines {
            if line.hasPrefix("direction ") {
                graph.direction = MermaidGraph(direction: String(line.dropFirst(10)).uppercased()).direction
                continue
            }
            if line.hasPrefix("classDef ") || line.hasPrefix("class ") || line.hasPrefix("hide ") || line.hasPrefix("style ") { continue }
            if line.hasSuffix("{") || line == "}" || line.hasPrefix("note ") || line == "--" || line.hasPrefix("end note") {
                return nil
            }
            if line.hasPrefix("state ") {
                let rest = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                if rest.hasPrefix("\""), let close = rest.dropFirst().firstIndex(of: "\""),
                   let asRange = rest.range(of: " as ", range: close..<rest.endIndex) {
                    let id = rest[asRange.upperBound...].trimmingCharacters(in: .whitespaces)
                    guard !id.isEmpty, let label = MermaidRenderer.labelLines(String(rest[rest.index(after: rest.startIndex)..<close])),
                          graph.node(id, lines: label, shape: .round) != nil else { return nil }
                    continue
                }
                let parts = rest.split(separator: " ").map(String.init)
                guard let id = parts.first else { return nil }
                let shape: MermaidGraph.Shape
                switch parts.dropFirst().first {
                case "<<choice>>": shape = .diamond
                case "<<fork>>", "<<join>>": shape = .bar
                case nil: shape = .round
                default: return nil
                }
                guard graph.node(id, lines: shape == .round ? [id] : [], shape: shape) != nil else { return nil }
                continue
            }
            if let arrow = line.range(of: "-->") {
                let source = line[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces)
                var target = line[arrow.upperBound...].trimmingCharacters(in: .whitespaces)
                var label: [String] = []
                if let colon = target.firstIndex(of: ":") {
                    guard let parsed = MermaidRenderer.labelLines(String(target[target.index(after: colon)...])) else { return nil }
                    label = parsed
                    target = target[..<colon].trimmingCharacters(in: .whitespaces)
                }
                guard let from = state(source, isSource: true, graph: &graph),
                      let to = state(target, isSource: false, graph: &graph),
                      graph.addEdge(MermaidGraph.Edge(from: from, to: to, label: label, dotted: false, thick: false,
                                                      arrowStart: false, arrowEnd: true)) else { return nil }
                continue
            }
            if let colon = line.firstIndex(of: ":") {
                let id = line[..<colon].trimmingCharacters(in: .whitespaces)
                guard isStateID(id), let text = MermaidRenderer.labelLines(String(line[line.index(after: colon)...])),
                      state(id, isSource: true, graph: &graph) != nil else { return nil }
                descriptions[id, default: []] += text
                continue
            }
            guard isStateID(line), state(line, isSource: true, graph: &graph) != nil else { return nil }
        }
        for (id, text) in descriptions {
            _ = graph.node(id, lines: [id] + text, shape: nil)
        }
        return graph.nodes.isEmpty ? nil : graph
    }

    private static func isStateID(_ id: String) -> Bool {
        !id.isEmpty && id.unicodeScalars.allSatisfy {
            $0 == "_" || $0 == "-" || CharacterSet.alphanumerics.contains($0)
        }
    }

    /// `[*]` is the start state as a source and the end state as a target.
    private static func state(_ id: String, isSource: Bool, graph: inout MermaidGraph) -> Int? {
        if id == "[*]" {
            return isSource ? graph.node("[*]start", lines: [], shape: .start) : graph.node("[*]end", lines: [], shape: .end)
        }
        guard isStateID(id) else { return nil }
        return graph.node(id, lines: nil, shape: .round)
    }
}

// MARK: Layered layout

enum MermaidLayout {
    static let fontSize = 14.0
    static let lineHeight = 18.0

    private struct Box {
        var width: Double
        var height: Double
        var x = 0.0
        var y = 0.0
    }

    static func size(of node: MermaidGraph.Node) -> (Double, Double) {
        let textWidth = node.lines.map { MermaidRenderer.textWidth($0, fontSize: fontSize) }.max() ?? 0
        let textHeight = Double(max(node.lines.count, 1)) * lineHeight
        switch node.shape {
        case .start, .end: return (20, 20)
        case .bar: return (70, 8)
        case .circle, .doubleCircle:
            let diameter = max(textWidth, textHeight) + 24
            return (diameter, diameter)
        case .diamond:
            if node.lines.isEmpty { return (28, 28) }
            return (textWidth * 1.5 + 30, textHeight * 1.5 + 24)
        case .hexagon: return (textWidth + 48, textHeight + 18)
        default: return (max(textWidth + 28, 40), textHeight + 18)
        }
    }

    static func svg(_ graph: MermaidGraph, index: Int) -> String {
        let count = graph.nodes.count
        // Ranks by longest path over the edges that remain after DFS back edges are dropped.
        var outgoing = Array(repeating: [Int](), count: count)
        for edge in graph.edges where edge.from != edge.to { outgoing[edge.from].append(edge.to) }
        var state = Array(repeating: 0, count: count) // 0 new, 1 on stack, 2 done
        var forward = Array(repeating: [Int](), count: count)
        var order: [Int] = []
        for root in 0..<count where state[root] == 0 {
            var stack: [(node: Int, next: Int)] = [(root, 0)]
            state[root] = 1
            while var top = stack.popLast() {
                if top.next < outgoing[top.node].count {
                    let target = outgoing[top.node][top.next]
                    top.next += 1
                    stack.append(top)
                    if state[target] == 0 {
                        forward[top.node].append(target)
                        state[target] = 1
                        stack.append((target, 0))
                    } else if state[target] == 2 {
                        forward[top.node].append(target)
                    }
                } else {
                    state[top.node] = 2
                    order.append(top.node)
                }
            }
        }
        var rank = Array(repeating: 0, count: count)
        for node in order.reversed() {
            for target in forward[node] { rank[target] = max(rank[target], rank[node] + 1) }
        }
        let rankCount = (rank.max() ?? 0) + 1
        var layers = Array(repeating: [Int](), count: rankCount)
        for node in 0..<count { layers[rank[node]].append(node) }
        // Barycentre ordering sweeps reduce crossings.
        var neighbours = Array(repeating: [Int](), count: count)
        for edge in graph.edges where edge.from != edge.to {
            neighbours[edge.from].append(edge.to)
            neighbours[edge.to].append(edge.from)
        }
        var position = Array(repeating: 0.0, count: count)
        func refreshPositions() {
            for layer in layers { for (offset, node) in layer.enumerated() { position[node] = Double(offset) } }
        }
        refreshPositions()
        for sweep in 0..<4 {
            let range = sweep % 2 == 0 ? Array(1..<max(1, rankCount)) : Array((0..<max(0, rankCount - 1)).reversed())
            for layerIndex in range {
                let adjacent = sweep % 2 == 0 ? layerIndex - 1 : layerIndex + 1
                func barycentre(_ node: Int) -> Double {
                    let linked = neighbours[node].filter { rank[$0] == adjacent }
                    return linked.isEmpty ? position[node] : linked.map { position[$0] }.reduce(0, +) / Double(linked.count)
                }
                layers[layerIndex].sort { barycentre($0) < barycentre($1) }
                refreshPositions()
            }
        }

        let horizontal = graph.direction == "LR" || graph.direction == "RL"
        var boxes = graph.nodes.map { node -> Box in
            let (width, height) = size(of: node)
            return Box(width: width, height: height)
        }
        let rankGap = horizontal ? 70.0 : 56.0
        let nodeGap = horizontal ? 24.0 : 30.0
        let margin = 16.0
        // Main axis: one band per rank; cross axis: nodes side by side, each band centred.
        var bandStart = margin
        var crossExtents: [Double] = []
        for layer in layers {
            let thickness = layer.map { horizontal ? boxes[$0].width : boxes[$0].height }.max() ?? 0
            var cross = 0.0
            for node in layer {
                if horizontal {
                    boxes[node].x = bandStart + (thickness - boxes[node].width) / 2
                    boxes[node].y = cross
                    cross += boxes[node].height + nodeGap
                } else {
                    boxes[node].y = bandStart + (thickness - boxes[node].height) / 2
                    boxes[node].x = cross
                    cross += boxes[node].width + nodeGap
                }
            }
            crossExtents.append(max(0, cross - nodeGap))
            bandStart += thickness + rankGap
        }
        let crossSize = crossExtents.max() ?? 0
        for (layerIndex, layer) in layers.enumerated() {
            let shift = margin + (crossSize - crossExtents[layerIndex]) / 2
            for node in layer {
                if horizontal { boxes[node].y += shift } else { boxes[node].x += shift }
            }
        }
        var width = horizontal ? bandStart - rankGap + margin : crossSize + 2 * margin
        var height = horizontal ? crossSize + 2 * margin : bandStart - rankGap + margin
        // Self loops and labels may reach past the nodes.
        width += 30
        height += 10
        if graph.direction == "BT" {
            for node in boxes.indices { boxes[node].y = height - boxes[node].y - boxes[node].height }
        } else if graph.direction == "RL" {
            for node in boxes.indices { boxes[node].x = width - boxes[node].x - boxes[node].width }
        }

        struct Pair: Hashable { let from: Int, to: Int }
        let pairs = Set(graph.edges.map { Pair(from: $0.from, to: $0.to) })
        // Bowed edges reach sideways past the node columns.
        if horizontal {
            height += 40
            for node in boxes.indices { boxes[node].y += 20 }
        } else {
            width += 40
            for node in boxes.indices { boxes[node].x += 20 }
        }
        var svg = MermaidSVG(width: width, height: height, index: index)
        for edge in graph.edges {
            let a = boxes[edge.from], b = boxes[edge.to]
            if edge.from == edge.to {
                let x = a.x + a.width, y = a.y + a.height / 2
                svg.path("M\(n(x)),\(n(y - 8)) C\(n(x + 28)),\(n(y - 22)) \(n(x + 28)),\(n(y + 22)) \(n(x)),\(n(y + 8))",
                         dotted: edge.dotted, thick: edge.thick, arrowStart: false, arrowEnd: edge.arrowEnd)
                svg.label(edge.label, x: x + 24, y: y)
                continue
            }
            // Opposite edges bow apart, and edges across several ranks bow around the nodes between.
            let ca = (a.x + a.width / 2, a.y + a.height / 2), cb = (b.x + b.width / 2, b.y + b.height / 2)
            let span = abs(rank[edge.to] - rank[edge.from])
            var bend = pairs.contains(Pair(from: edge.to, to: edge.from)) ? 12.0 : 0
            if span > 1 { bend += 24 + 18 * Double(span - 2) }
            let length = max(1, ((cb.0 - ca.0) * (cb.0 - ca.0) + (cb.1 - ca.1) * (cb.1 - ca.1)).squareRoot())
            let normal = (-(cb.1 - ca.1) / length, (cb.0 - ca.0) / length)
            let middle = ((ca.0 + cb.0) / 2, (ca.1 + cb.1) / 2)
            let control = (middle.0 + normal.0 * bend * 2, middle.1 + normal.1 * bend * 2)
            let start = boundary(of: a, shape: graph.nodes[edge.from].shape, toward: bend == 0 ? cb : control)
            let end = boundary(of: b, shape: graph.nodes[edge.to].shape, toward: bend == 0 ? ca : control)
            let d = bend == 0
                ? "M\(n(start.0)),\(n(start.1)) L\(n(end.0)),\(n(end.1))"
                : "M\(n(start.0)),\(n(start.1)) Q\(n(control.0)),\(n(control.1)) \(n(end.0)),\(n(end.1))"
            svg.path(d, dotted: edge.dotted, thick: edge.thick, arrowStart: edge.arrowStart, arrowEnd: edge.arrowEnd)
            svg.label(edge.label, x: (start.0 + end.0) / 2 + normal.0 * bend, y: (start.1 + end.1) / 2 + normal.1 * bend)
        }
        for (offset, node) in graph.nodes.enumerated() { svg.node(node, box: (boxes[offset].x, boxes[offset].y, boxes[offset].width, boxes[offset].height)) }
        return svg.finish()
    }

    /// Where the segment from the box centre toward `target` leaves the node outline.
    private static func boundary(of box: Box, shape: MermaidGraph.Shape, toward target: (Double, Double)) -> (Double, Double) {
        let cx = box.x + box.width / 2, cy = box.y + box.height / 2
        let dx = target.0 - cx, dy = target.1 - cy
        guard dx != 0 || dy != 0 else { return (cx, cy) }
        let hw = box.width / 2, hh = box.height / 2
        let scale: Double
        switch shape {
        case .circle, .doubleCircle, .start, .end:
            scale = hw / (dx * dx + dy * dy).squareRoot()
        case .diamond:
            scale = 1 / (abs(dx) / hw + abs(dy) / hh)
        default:
            scale = min(dx == 0 ? .infinity : hw / abs(dx), dy == 0 ? .infinity : hh / abs(dy))
        }
        return (cx + dx * scale, cy + dy * scale)
    }

    static func n(_ value: Double) -> String { String(format: "%.1f", value) }
}

/// Accumulates SVG markup; every colour is the surrounding text colour, so diagrams follow the reader theme.
struct MermaidSVG {
    let width: Double
    let height: Double
    let index: Int
    private var body = ""

    init(width: Double, height: Double, index: Int) {
        self.width = width
        self.height = height
        self.index = index
    }

    private var arrowID: String { "tv-mermaid-\(index)-arrow" }

    mutating func path(_ d: String, dotted: Bool, thick: Bool, arrowStart: Bool, arrowEnd: Bool) {
        body += "<path d=\"\(d)\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"\(thick ? 3 : 1.5)\""
        if dotted { body += " stroke-dasharray=\"5 4\"" }
        if arrowStart { body += " marker-start=\"url(#\(arrowID))\"" }
        if arrowEnd { body += " marker-end=\"url(#\(arrowID))\"" }
        body += "/>"
    }

    mutating func line(x1: Double, y1: Double, x2: Double, y2: Double, dashed: Bool = false, arrow: Bool = false, width: Double = 1.5) {
        body += "<line x1=\"\(MermaidLayout.n(x1))\" y1=\"\(MermaidLayout.n(y1))\" x2=\"\(MermaidLayout.n(x2))\" y2=\"\(MermaidLayout.n(y2))\""
            + " stroke=\"currentColor\" stroke-width=\"\(width)\""
        if dashed { body += " stroke-dasharray=\"5 4\"" }
        if arrow { body += " marker-end=\"url(#\(arrowID))\"" }
        body += "/>"
    }

    mutating func rect(x: Double, y: Double, width: Double, height: Double, radius: Double = 0, fillOpacity: Double = 0.07,
                       dashed: Bool = false) {
        body += "<rect x=\"\(MermaidLayout.n(x))\" y=\"\(MermaidLayout.n(y))\" width=\"\(MermaidLayout.n(width))\" height=\"\(MermaidLayout.n(height))\""
        if radius > 0 { body += " rx=\"\(MermaidLayout.n(radius))\"" }
        body += " fill=\"currentColor\" fill-opacity=\"\(fillOpacity)\" stroke=\"currentColor\" stroke-width=\"1.2\""
        if dashed { body += " stroke-dasharray=\"4 3\"" }
        body += "/>"
    }

    mutating func text(_ lines: [String], x: Double, y: Double, anchor: String = "middle", bold: Bool = false, size: Double = MermaidLayout.fontSize) {
        guard !lines.isEmpty else { return }
        let top = y - Double(lines.count - 1) * MermaidLayout.lineHeight / 2
        body += "<text x=\"\(MermaidLayout.n(x))\" y=\"\(MermaidLayout.n(top))\" text-anchor=\"\(anchor)\" dominant-baseline=\"central\""
            + " font-size=\"\(MermaidLayout.n(size))\" fill=\"currentColor\"" + (bold ? " font-weight=\"bold\"" : "") + ">"
        for (offset, line) in lines.enumerated() {
            body += "<tspan x=\"\(MermaidLayout.n(x))\"" + (offset == 0 ? "" : " dy=\"\(MermaidLayout.n(MermaidLayout.lineHeight))\"") + ">"
                + MDText.escape(line) + "</tspan>"
        }
        body += "</text>"
    }

    /// An edge label on a backdrop in the page colour, so it reads over the line.
    mutating func label(_ lines: [String], x: Double, y: Double) {
        guard !lines.isEmpty, lines.contains(where: { !$0.isEmpty }) else { return }
        let textWidth = lines.map { MermaidRenderer.textWidth($0, fontSize: 12) }.max() ?? 0
        let boxHeight = Double(lines.count) * MermaidLayout.lineHeight
        body += "<rect x=\"\(MermaidLayout.n(x - textWidth / 2 - 4))\" y=\"\(MermaidLayout.n(y - boxHeight / 2))\" width=\"\(MermaidLayout.n(textWidth + 8))\""
            + " height=\"\(MermaidLayout.n(boxHeight))\" style=\"fill: var(--tv-bg, #ffffff)\" fill-opacity=\"0.9\"/>"
        text(lines, x: x, y: y, size: 12)
    }

    mutating func node(_ node: MermaidGraph.Node, box: (x: Double, y: Double, width: Double, height: Double)) {
        let (x, y, w, h) = box
        let cx = x + w / 2, cy = y + h / 2
        let n = MermaidLayout.n
        switch node.shape {
        case .start:
            body += "<circle cx=\"\(n(cx))\" cy=\"\(n(cy))\" r=\"\(n(w / 2))\" fill=\"currentColor\"/>"
            return
        case .end:
            body += "<circle cx=\"\(n(cx))\" cy=\"\(n(cy))\" r=\"\(n(w / 2))\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.5\"/>"
            body += "<circle cx=\"\(n(cx))\" cy=\"\(n(cy))\" r=\"\(n(w / 2 - 4))\" fill=\"currentColor\"/>"
            return
        case .bar:
            body += "<rect x=\"\(n(x))\" y=\"\(n(y))\" width=\"\(n(w))\" height=\"\(n(h))\" rx=\"2\" fill=\"currentColor\"/>"
            return
        case .circle, .doubleCircle:
            body += "<circle cx=\"\(n(cx))\" cy=\"\(n(cy))\" r=\"\(n(w / 2))\" fill=\"currentColor\" fill-opacity=\"0.07\" stroke=\"currentColor\" stroke-width=\"1.2\"/>"
            if node.shape == .doubleCircle {
                body += "<circle cx=\"\(n(cx))\" cy=\"\(n(cy))\" r=\"\(n(w / 2 - 4))\" fill=\"none\" stroke=\"currentColor\" stroke-width=\"1.2\"/>"
            }
        case .diamond:
            body += "<polygon points=\"\(n(cx)),\(n(y)) \(n(x + w)),\(n(cy)) \(n(cx)),\(n(y + h)) \(n(x)),\(n(cy))\""
                + " fill=\"currentColor\" fill-opacity=\"0.07\" stroke=\"currentColor\" stroke-width=\"1.2\"/>"
        case .hexagon:
            let inset = min(16, w / 4)
            body += "<polygon points=\"\(n(x + inset)),\(n(y)) \(n(x + w - inset)),\(n(y)) \(n(x + w)),\(n(cy)) \(n(x + w - inset)),\(n(y + h)) \(n(x + inset)),\(n(y + h)) \(n(x)),\(n(cy))\""
                + " fill=\"currentColor\" fill-opacity=\"0.07\" stroke=\"currentColor\" stroke-width=\"1.2\"/>"
        case .parallelogram, .asymmetric:
            let skew = min(12, w / 6)
            let points = node.shape == .asymmetric
                ? "\(n(x)),\(n(y)) \(n(x + w)),\(n(y)) \(n(x + w)),\(n(y + h)) \(n(x)),\(n(y + h)) \(n(x + skew)),\(n(cy))"
                : "\(n(x + skew)),\(n(y)) \(n(x + w)),\(n(y)) \(n(x + w - skew)),\(n(y + h)) \(n(x)),\(n(y + h))"
            body += "<polygon points=\"\(points)\" fill=\"currentColor\" fill-opacity=\"0.07\" stroke=\"currentColor\" stroke-width=\"1.2\"/>"
        case .round: rect(x: x, y: y, width: w, height: h, radius: 8)
        case .stadium: rect(x: x, y: y, width: w, height: h, radius: h / 2)
        case .cylinder: rect(x: x, y: y, width: w, height: h, radius: 10)
        case .subroutine:
            rect(x: x, y: y, width: w, height: h)
            line(x1: x + 6, y1: y, x2: x + 6, y2: y + h, width: 1.2)
            line(x1: x + w - 6, y1: y, x2: x + w - 6, y2: y + h, width: 1.2)
        case .rect: rect(x: x, y: y, width: w, height: h)
        }
        text(node.lines, x: cx, y: cy)
    }

    func finish() -> String {
        let n = MermaidLayout.n
        return "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 \(n(width)) \(n(height))\" width=\"\(n(width))\" height=\"\(n(height))\""
            + " role=\"img\" font-family=\"-apple-system, sans-serif\">"
            + "<defs><marker id=\"\(arrowID)\" viewBox=\"0 0 10 10\" refX=\"9\" refY=\"5\" markerWidth=\"7\" markerHeight=\"7\""
            + " orient=\"auto-start-reverse\"><path d=\"M0,0 L10,5 L0,10 z\" fill=\"currentColor\"/></marker></defs>"
            + body + "</svg>"
    }
}

// MARK: Sequence diagrams

struct MermaidSequence {
    struct Participant {
        let id: String
        var label: [String]
        var actor: Bool
    }

    enum Event {
        case message(from: Int, to: Int, text: [String], dashed: Bool, arrow: Bool, cross: Bool)
        case note(first: Int, last: Int, side: String, text: [String])
        case frameStart(kind: String, label: String)
        case frameDivider(label: String)
        case frameEnd
    }

    var participants: [Participant] = []
    var events: [Event] = []
    var autonumber = false
}

enum MermaidSequenceParser {
    static func parse(_ lines: [String]) -> MermaidSequence? {
        var diagram = MermaidSequence()
        var indexByID: [String: Int] = [:]
        var openFrames = 0
        func participant(_ raw: String) -> Int? {
            let id = raw.trimmingCharacters(in: .whitespaces)
            guard !id.isEmpty, id.count <= 100, !id.contains(" ") || id.hasPrefix("\"") else { return nil }
            if let existing = indexByID[id] { return existing }
            guard diagram.participants.count < 40 else { return nil }
            diagram.participants.append(MermaidSequence.Participant(id: id, label: [id], actor: false))
            indexByID[id] = diagram.participants.count - 1
            return diagram.participants.count - 1
        }
        let arrows: [(token: String, dashed: Bool, arrow: Bool, cross: Bool)] = [
            ("-->>", true, true, false), ("->>", false, true, false), ("--x", true, true, true), ("-x", false, true, true),
            ("--)", true, true, false), ("-)", false, true, false), ("-->", true, false, false), ("->", false, false, false),
        ]
        for line in lines {
            guard diagram.events.count < 500 else { return nil }
            let lower = line.lowercased()
            let keyword = lower.split(separator: " ").first.map(String.init) ?? ""
            switch keyword {
            case "participant", "actor":
                var rest = line.dropFirst(keyword.count).trimmingCharacters(in: .whitespaces)
                var label: String?
                if let range = rest.range(of: " as ") {
                    label = rest[range.upperBound...].trimmingCharacters(in: .whitespaces)
                    rest = rest[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
                }
                guard let index = participant(rest) else { return nil }
                if let label { diagram.participants[index].label = MermaidRenderer.labelLines(label) ?? [label] }
                diagram.participants[index].actor = keyword == "actor"
                continue
            case "autonumber":
                diagram.autonumber = true
                continue
            case "activate", "deactivate", "title", "box", "create", "destroy", "links", "link", "properties":
                if keyword == "box" { return nil }
                continue
            case "loop", "alt", "opt", "par", "critical", "break", "rect":
                openFrames += 1
                let label = keyword == "rect" ? "" : String(line.dropFirst(keyword.count)).trimmingCharacters(in: .whitespaces)
                diagram.events.append(.frameStart(kind: keyword == "rect" ? "" : keyword, label: label))
                continue
            case "else", "and", "option":
                guard openFrames > 0 else { return nil }
                diagram.events.append(.frameDivider(label: String(line.dropFirst(keyword.count)).trimmingCharacters(in: .whitespaces)))
                continue
            case "end":
                guard openFrames > 0 else { return nil }
                openFrames -= 1
                diagram.events.append(.frameEnd)
                continue
            case "note":
                guard let colon = line.firstIndex(of: ":") else { return nil }
                let placement = line[..<colon].dropFirst(4).trimmingCharacters(in: .whitespaces)
                let words = placement.split(separator: " ", maxSplits: 2).map(String.init)
                let side: String
                let targets: String
                if words.first?.lowercased() == "over", words.count >= 2 {
                    side = "over"
                    targets = words.dropFirst().joined(separator: " ")
                } else if words.count == 3, ["left", "right"].contains(words[0].lowercased()), words[1].lowercased() == "of" {
                    side = words[0].lowercased()
                    targets = words[2]
                } else {
                    return nil
                }
                let ids = targets.split(separator: ",").compactMap { participant(String($0)) }
                guard !ids.isEmpty, let text = MermaidRenderer.labelLines(String(line[line.index(after: colon)...])) else { return nil }
                diagram.events.append(.note(first: ids.min()!, last: ids.max()!, side: side, text: text))
                continue
            default:
                break
            }
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let head = String(line[..<colon])
            guard let arrow = arrows.first(where: { head.contains($0.token) }), let range = head.range(of: arrow.token) else { return nil }
            var target = String(head[range.upperBound...])
            if target.hasPrefix("+") || target.hasPrefix("-") { target.removeFirst() }
            guard let from = participant(String(head[..<range.lowerBound])), let to = participant(target),
                  let text = MermaidRenderer.labelLines(String(line[line.index(after: colon)...])) else { return nil }
            diagram.events.append(.message(from: from, to: to, text: text, dashed: arrow.dashed, arrow: arrow.arrow, cross: arrow.cross))
        }
        guard openFrames == 0, !diagram.participants.isEmpty else { return nil }
        return diagram
    }
}

enum MermaidSequenceLayout {
    static func svg(_ diagram: MermaidSequence, index: Int) -> String {
        let fontSize = MermaidLayout.fontSize
        let headerWidths = diagram.participants.map { participant in
            max(90, (participant.label.map { MermaidRenderer.textWidth($0, fontSize: fontSize) }.max() ?? 0) + 30)
        }
        var spacing = (headerWidths.max() ?? 90) + 40
        for event in diagram.events {
            if case let .message(from, to, text, _, _, _) = event, from != to {
                let width = (text.map { MermaidRenderer.textWidth($0, fontSize: 12) }.max() ?? 0) + 36
                spacing = max(spacing, min(width / Double(abs(to - from)), 420))
            }
        }
        let margin = 20.0
        let headerHeight = 22.0 + Double(diagram.participants.map(\.label.count).max() ?? 1) * MermaidLayout.lineHeight
        let x = diagram.participants.indices.map { margin + (headerWidths.max() ?? 90) / 2 + Double($0) * spacing }
        let left = margin, right = (x.last ?? margin) + (headerWidths.max() ?? 90) / 2 + margin
        var y = margin + headerHeight + 20
        var svg = MermaidSVG(width: 0, height: 0, index: index)
        var frames: [(start: Double, kind: String, label: String, dividers: [(Double, String)])] = []
        var number = 0
        var drawn = ""
        var extent = right
        for event in diagram.events {
            switch event {
            case let .message(from, to, text, dashed, arrow, cross):
                number += 1
                let lines = diagram.autonumber ? ["\(number). " + (text.first ?? "")] + text.dropFirst() : text
                let textHeight = Double(lines.count) * MermaidLayout.lineHeight
                if from == to {
                    let labelWidth = lines.map { MermaidRenderer.textWidth($0, fontSize: 12) }.max() ?? 0
                    extent = max(extent, x[from] + 10 + max(labelWidth, 40))
                    svg.text(lines, x: x[from] + 10, y: y + textHeight / 2 - 4, anchor: "start", size: 12)
                    let top = y + textHeight + 2
                    svg.path("M\(MermaidLayout.n(x[from])),\(MermaidLayout.n(top)) h36 v22 h-36", dotted: dashed, thick: false,
                             arrowStart: false, arrowEnd: arrow)
                    y = top + 36
                } else {
                    svg.text(lines, x: (x[from] + x[to]) / 2, y: y + textHeight / 2 - 2, size: 12)
                    let lineY = y + textHeight + 4
                    svg.line(x1: x[from], y1: lineY, x2: x[to], y2: lineY, dashed: dashed, arrow: arrow)
                    if cross {
                        let cx = x[to] + (x[to] > x[from] ? -6 : 6)
                        svg.line(x1: cx - 5, y1: lineY - 5, x2: cx + 5, y2: lineY + 5)
                        svg.line(x1: cx - 5, y1: lineY + 5, x2: cx + 5, y2: lineY - 5)
                    }
                    y = lineY + 18
                }
            case let .note(first, last, side, text):
                let textWidth = (text.map { MermaidRenderer.textWidth($0, fontSize: 12) }.max() ?? 0) + 20
                let height = Double(text.count) * MermaidLayout.lineHeight + 12
                let noteX: Double, width: Double
                switch side {
                case "left": width = textWidth; noteX = max(2, x[first] - 10 - width)
                case "right": width = textWidth; noteX = x[first] + 10
                default:
                    width = max(textWidth, x[last] - x[first] + 40)
                    noteX = (x[first] + x[last]) / 2 - width / 2
                }
                extent = max(extent, noteX + width)
                svg.rect(x: noteX, y: y, width: width, height: height, fillOpacity: 0.12)
                svg.text(text, x: noteX + width / 2, y: y + height / 2, size: 12)
                y += height + 14
            case let .frameStart(kind, label):
                frames.append((y, kind, label, []))
                y += kind.isEmpty ? 10 : 30
            case let .frameDivider(label):
                guard !frames.isEmpty else { break }
                frames[frames.count - 1].dividers.append((y, label))
                y += 26
            case .frameEnd:
                guard let frame = frames.popLast() else { break }
                let inset = Double(frames.count) * 8
                let frameLeft = left + inset, frameWidth = right - left - 2 * inset
                var frameMarkup = MermaidSVG(width: 0, height: 0, index: index)
                frameMarkup.rect(x: frameLeft, y: frame.start, width: frameWidth, height: y - frame.start, fillOpacity: frame.kind.isEmpty ? 0.05 : 0.02, dashed: false)
                if !frame.kind.isEmpty {
                    let tag = frame.kind + (frame.label.isEmpty ? "" : " [\(frame.label)]")
                    frameMarkup.text([tag], x: frameLeft + 6, y: frame.start + 12, anchor: "start", bold: true, size: 12)
                }
                for (dividerY, label) in frame.dividers {
                    frameMarkup.line(x1: frameLeft, y1: dividerY, x2: frameLeft + frameWidth, y2: dividerY, dashed: true, width: 1)
                    if !label.isEmpty { frameMarkup.text(["[\(label)]"], x: frameLeft + 6, y: dividerY + 12, anchor: "start", size: 12) }
                }
                drawn += frameMarkup.bodyMarkup
                y += 10
            }
        }
        let bottom = y + 10
        var frame = MermaidSVG(width: max(right, extent + margin), height: bottom + headerHeight + margin, index: index)
        // Lifelines, then the participant boxes at the top and bottom.
        for (offset, participant) in diagram.participants.enumerated() {
            frame.line(x1: x[offset], y1: margin + headerHeight, x2: x[offset], y2: bottom, dashed: true, width: 1)
            let width = headerWidths[offset]
            for top in [margin, bottom] {
                frame.rect(x: x[offset] - width / 2, y: top, width: width, height: headerHeight, radius: participant.actor ? headerHeight / 2 : 3)
                frame.text(participant.label, x: x[offset], y: top + headerHeight / 2)
            }
        }
        frame.append(drawn)
        frame.append(svg.bodyMarkup)
        return frame.finish()
    }
}

extension MermaidSVG {
    var bodyMarkup: String { body }
    mutating func append(_ markup: String) { body += markup }
}
