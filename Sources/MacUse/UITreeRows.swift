import Foundation

/// The accessibility tree as one short row per element. The nested JSON of a browser window runs
/// to tens of thousands of characters and pushes everything else out of a model's context.
enum UITreeRows {
    static let defaultMaxElements = 250
    static let maximumElements = NativeElementID.maximumNodes

    /// Layout wrappers that say nothing by themselves; their children are shown in their place.
    private static let wrappers: Set<String> = ["AXGroup", "AXScrollArea", "AXSplitGroup", "AXLayoutArea", "AXUnknown"]
    private static let quietActions: Set<String> = ["AXShowMenu", "AXScrollToVisible", "AXShowDefaultUI", "AXShowAlternateUI", "AXRaise"]

    private struct Node {
        let id: String
        let role: String
        let fields: [String: String]
        let actions: [String]
        let children: [Node]
        let truncated: Bool
        let isSelected: Bool
        let rowsNotVisible: Int

        init(_ object: [String: Any]) {
            id = object["id"] as? String ?? ""
            role = object["role"] as? String ?? ""
            var fields: [String: String] = [:]
            for key in ["title", "description", "value", "identifier", "subrole"] {
                if let text = object[key] as? String, !text.isEmpty { fields[key] = text }
            }
            self.fields = fields
            actions = (object["actions"] as? [String] ?? []).filter { !UITreeRows.quietActions.contains($0) }
            children = (object["children"] as? [[String: Any]] ?? []).map(Node.init)
            truncated = object["truncated"] as? Bool == true
            isSelected = object["selected"] as? Bool == true
            rowsNotVisible = object["rows_not_visible"] as? Int ?? 0
        }

        var isWrapper: Bool {
            UITreeRows.wrappers.contains(role) && ["title", "description", "value", "identifier"].allSatisfy { fields[$0] == nil }
        }

        func matches(_ needles: [String]) -> Bool {
            let haystack = ([role] + ["title", "description", "value", "identifier"].compactMap { fields[$0] }).joined(separator: "\n").lowercased()
            return needles.contains { haystack.contains($0) }
        }
    }

    /// An element as it is listed, and its texts uncut.
    private struct Row {
        let id: String
        let depth: Int
        let shown: String
        let texts: [String]
        var line: String { "- [\(id)] " + shown }
    }

    /// `query` is a case-insensitive substring, with `a|b` for alternatives. Matching rows keep
    /// their ancestors and their ids. Returns nil when `tree` is not the serialized AX tree.
    /// `actionsOf` is asked only for the rows returned: it costs one round trip to the app per element.
    static func render(tree: String, maxElements: Int = defaultMaxElements, query: String? = nil,
                       actionsOf: ((String) -> [String])? = nil) -> String? {
        read(tree, maxElements: maxElements, query: query, actionsOf: actionsOf).map { rows, notes in
            (rows.map { String(repeating: "  ", count: $0.depth) + $0.line } + notes).joined(separator: "\n")
        }
    }

    private static func read(_ tree: String, maxElements: Int = maximumElements, query: String? = nil,
                             actionsOf: ((String) -> [String])? = nil) -> (rows: [Row], notes: [String])? {
        guard let data = tree.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], object["id"] != nil else { return nil }
        let needles = needles(query)
        let limit = min(max(maxElements, 1), maximumElements)
        var rows: [Row] = []
        var hidden = 0
        var cut = false

        func kept(_ node: Node) -> Bool {
            needles.isEmpty || node.matches(needles) || node.children.contains(where: kept)
        }
        func quoted(_ text: String) -> String {
            "\"" + String(text.prefix(80)).replacingOccurrences(of: "\n", with: " ") + (text.count > 80 ? "…" : "") + "\""
        }
        func visit(_ node: Node, depth: Int, parent: Node?) {
            if node.truncated { cut = true; return }
            guard kept(node) else { return }
            // A text row that only repeats its parent's label adds length and nothing else.
            let label = node.fields["value"] ?? node.fields["title"]
            let echo = node.role == "AXStaticText" && node.children.isEmpty && label != nil
                && [parent?.fields["title"], parent?.fields["description"]].contains(label)
            if echo { return }
            var next = depth
            if !node.isWrapper || parent == nil {
                next += 1
                if rows.count < limit {
                    var row = node.role
                    if let title = node.fields["title"] { row += " " + quoted(title) }
                    if let description = node.fields["description"], description != node.fields["title"] { row += " (" + String(description.prefix(80)) + ")" }
                    if let value = node.fields["value"], value != node.fields["title"] { row += " = " + quoted(value) }
                    if let identifier = node.fields["identifier"] { row += " #" + String(identifier.prefix(40)) }
                    if node.isSelected { row += " selected" }
                    let actions = actionsOf.map { $0(node.id).filter { !quietActions.contains($0) } } ?? node.actions
                    if node.rowsNotVisible > 0 { row += " {\(node.rowsNotVisible) more rows not visible}" }
                    if !actions.isEmpty { row += " [" + actions.map { $0.replacingOccurrences(of: "AX", with: "") }.joined(separator: ",") + "]" }
                    rows.append(Row(id: node.id, depth: depth, shown: row, texts: [node.role] + ["title", "description", "value", "identifier"].map { node.fields[$0] ?? "" }
                        + ["\(node.rowsNotVisible)", "\(node.isSelected)"] + node.actions))
                } else {
                    hidden += 1
                }
            }
            for child in node.children { visit(child, depth: next, parent: node) }
        }
        visit(Node(object), depth: 0, parent: nil)

        var notes: [String] = []
        if hidden > 0 { notes.append("\(hidden) more element(s) not shown: pass query to narrow, or a larger max_elements") }
        if cut { notes.append("the window has more than \(NativeElementID.maximumNodes) elements; the rest were not read") }
        if rows.isEmpty, !needles.isEmpty { notes.append(noMatch) }
        return (rows, notes.map { "… " + $0 })
    }

    /// All that the tree shows, without ids: the same for two trees that only differ in how they are built.
    static func content(of tree: String) -> String {
        read(tree).map { rows, notes in (rows.map { $0.texts.joined(separator: "\t") } + notes).joined(separator: "\n") } ?? tree
    }

    static let noMatch = "no element matches the query"

    static func needles(_ query: String?) -> [String] {
        (query ?? "").lowercased().split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    /// Whether a query found nothing in a tree that left rows of a list out.
    static func missesHiddenRows(result text: String, query: String?) -> Bool {
        let needles = needles(query)
        guard !needles.isEmpty, text.contains("\"rows_not_visible\""), let tree = tree(in: text),
              let object = (try? JSONSerialization.jsonObject(with: Data(tree.utf8))) as? [String: Any] else { return false }
        func found(_ node: Node) -> Bool { node.matches(needles) || node.children.contains(where: found) }
        return !found(Node(object))
    }

    static let nothingChanged = "nothing in the window's tree changed"

    /// What an action changed: rows of `after` that were not in `before`, and how many disappeared.
    /// With this in the action's result the caller does not have to read the window again to see it.
    static func changes(from before: String, to after: String, limit: Int = 40) -> String? {
        guard let old = read(before)?.rows, let (new, notes) = read(after) else { return nil }
        var remaining = Dictionary(grouping: old, by: \.texts)
        let added = new.filter { remaining[$0.texts]?.popLast() == nil }
        let left = remaining.values.joined(), stillThere = Set(added.map(\.id))
        // An element that is still there with a new title or value is in the list, not gone.
        let gone = left.filter { !stillThere.contains($0.id) }.count
        // A sorted list has the rows it had.
        let counts = [old, new].map { Dictionary($0.map { ($0.texts, 1) }, uniquingKeysWith: +) }
        let order = [old, new].map { $0.map(\.texts).filter { counts[0][$0] == counts[1][$0] } }
        let sorted = order[0] == order[1] ? [] : ["the rows that stayed are in another order: read the window again to see it"]
        guard !added.isEmpty || gone > 0 || !sorted.isEmpty else { return nothingChanged }
        let alike = Dictionary(left.map { ($0.shown, $0.texts) }, uniquingKeysWith: { first, _ in first })
        let lines = added.prefix(limit).map { row -> String in
            // What was typed at the end of a long text is past what the row shows of it.
            guard let end = alike[row.shown].flatMap({ zip($0, row.texts).first { $0 != $1 }?.1.suffix(60) }) else { return row.line }
            return row.line + " ending \"\(end.replacingOccurrences(of: "\n", with: " "))\""
        }
        return (lines + (added.count > limit ? ["… \(added.count - limit) more changed row(s)"] : [])
            + (gone > 0 ? ["\(gone) earlier row(s) gone"] : []) + sorted + notes).joined(separator: "\n")
    }

    /// The JSON of a get_ui_tree result.
    static func tree(in result: String) -> Substring? {
        guard let start = result.range(of: "\nui_tree: ") else { return nil }
        return result[start.upperBound..<(result.range(of: "\nocr: ", range: start.upperBound..<result.endIndex)?.lowerBound ?? result.endIndex)]
    }

    /// A row without the content of its field; text that is not in a field stays.
    static func withoutValue(_ row: String) -> String {
        if row.contains("AXStaticText") || row.contains("AXHeading") { return row }
        return row.replacingOccurrences(of: #" = ".*?"(?= |$)"#, with: "", options: .regularExpression)
    }

    /// Replaces the JSON after `ui_tree: ` in a get_ui_tree result, leaving the observation line
    /// before it and the `ocr:` line after it as they are.
    static func rewrite(result text: String, maxElements: Int, query: String?, actionsOf: ((String) -> [String])? = nil) -> String {
        guard let tree = tree(in: text), let rows = render(tree: String(tree), maxElements: maxElements, query: query, actionsOf: actionsOf) else { return text }
        return replacingTree(in: text, with: rows)
    }

    static func replacingTree(in text: String, with rows: String) -> String {
        guard let tree = tree(in: text) else { return text }
        return String(text[..<tree.startIndex].dropLast()) + "\n" + rows + String(text[tree.endIndex...])
    }
}
