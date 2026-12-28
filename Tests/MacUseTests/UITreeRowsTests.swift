import XCTest
@testable import MacUse

final class UITreeRowsTests: XCTestCase {
    private func json(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    private func node(_ id: Int, _ role: String, title: String? = nil, value: String? = nil, description: String? = nil,
                      actions: [String] = [], _ children: [[String: Any]] = []) -> [String: Any] {
        var object: [String: Any] = ["id": "ax_\(id)", "role": role]
        if let title { object["title"] = title }
        if let value { object["value"] = value }
        if let description { object["description"] = description }
        if !actions.isEmpty { object["actions"] = actions }
        if !children.isEmpty { object["children"] = children }
        return object
    }

    private var window: [String: Any] {
        node(0, "AXWindow", title: "Apps", [
            node(1, "AXGroup", [
                node(2, "AXButton", title: "Create New App", actions: ["AXPress", "AXShowMenu"], [node(3, "AXStaticText", value: "Create New App")]),
                node(4, "AXTextField", value: "https://api.slack.com/apps", description: "Address and search bar"),
            ]),
            node(5, "AXGroup", title: "Your Apps", [node(6, "AXLink", title: "Bot", actions: ["AXPress"])]),
        ])
    }

    // The caller must be able to skip a second read, so a change is told once and unchanged rows are not.
    func testChangesNameOnlyWhatTheActionChanged() throws {
        func form(_ value: String, _ extra: [[String: Any]] = []) throws -> String {
            try json(node(0, "AXWindow", title: "W", extra + [node(1, "AXTextField", value: value), node(2, "AXButton", title: "Save")]))
        }
        let changes = try XCTUnwrap(UITreeRows.changes(from: form("a"), to: form("b", [node(3, "AXSheet", title: "Saved")])))
        XCTAssertTrue(changes.contains("[ax_3] AXSheet \"Saved\""))
        XCTAssertTrue(changes.contains("AXTextField = \"b\""))
        XCTAssertFalse(changes.contains("Save\" "))
        XCTAssertFalse(changes.contains("AXButton"))
        XCTAssertEqual(try UITreeRows.changes(from: form("a"), to: form("a")), UITreeRows.nothingChanged)
    }

    func testAChangePastTheEndOfARowIsReportedWithTheEndOfTheText() throws {
        // Text was added to a field of 120 characters, and the answer was that nothing changed: a reason to type it twice.
        func form(_ value: String) throws -> String { try json(node(0, "AXWindow", title: "W", [node(1, "AXTextArea", value: value), node(2, "AXButton", title: "Save")])) }
        let long = String(repeating: "word ", count: 24)
        let changes = try XCTUnwrap(UITreeRows.changes(from: form(long), to: form(long + "and the end")))
        XCTAssertTrue(changes.hasPrefix("- [ax_1] AXTextArea = \"word "), changes)
        XCTAssertTrue(changes.hasSuffix("and the end\""), changes)
        XCTAssertFalse(changes.contains("AXButton"))
        XCTAssertFalse(try XCTUnwrap(UITreeRows.changes(from: form("a"), to: form(long))).contains("ending"), "a row that differs where it is shown needs no more")

        // A document is longer than what the tree carries of it.
        let shown = ComputerUseNativeHostBackend.NativePlatform.abridged
        let document = String(repeating: "word ", count: 100), middle = document.index(document.startIndex, offsetBy: 300)
        XCTAssertTrue(try XCTUnwrap(UITreeRows.changes(from: form(shown(document)), to: form(shown(document + "and the end")))).hasSuffix("and the end\""))
        XCTAssertNotEqual(try UITreeRows.changes(from: form(shown(document)), to: form(shown(document[..<middle] + "typed here " + document[middle...]))), UITreeRows.nothingChanged)
        XCTAssertTrue(shown(document).hasPrefix(document.prefix(200)), "a query finds what it found before")
        XCTAssertEqual(shown(long), long)
    }

    func testAnEmptyGroupIsNoChange() throws {
        // AppKit leaves one behind in a button that was pressed.
        func form(_ extra: [[String: Any]]) throws -> String { try json(node(0, "AXWindow", title: "W", [node(1, "AXButton", title: "Save", extra)])) }
        XCTAssertEqual(try UITreeRows.changes(from: form([]), to: form([node(9, "AXGroup")])), UITreeRows.nothingChanged)
        XCTAssertEqual(try UITreeRows.content(of: form([])), try UITreeRows.content(of: form([node(9, "AXGroup")])))
    }

    func testAChosenRowOfAListSaysSo() throws {
        // A press on a row of a list only selects it. Without a word of that it looked as if nothing had happened.
        func list(_ chosen: Bool) throws -> String {
            var row = node(1, "AXRow", [node(2, "AXCell", [node(3, "AXStaticText", value: "Bruno")])])
            if chosen { row["selected"] = true }
            return try json(node(0, "AXWindow", title: "W", [row]))
        }
        XCTAssertEqual(try UITreeRows.changes(from: list(false), to: list(true)), "- [ax_1] AXRow selected")
        XCTAssertNotEqual(try UITreeRows.content(of: list(false)), try UITreeRows.content(of: list(true)))
    }

    func testASortedListIsAChange() throws {
        // It has the rows it had. Told that nothing changed, the caller presses the column again and turns the order back.
        func list(_ names: [String]) throws -> String { try json(node(0, "AXWindow", title: "W", names.enumerated().map { node($0 + 1, "AXStaticText", value: $1) })) }
        let changes = try XCTUnwrap(UITreeRows.changes(from: list(["b", "a", "b"]), to: list(["a", "b", "b"])))
        XCTAssertNotEqual(changes, UITreeRows.nothingChanged)
        XCTAssertTrue(changes.contains("order"), changes)
        XCTAssertNotEqual(try UITreeRows.content(of: list(["b", "a"])), try UITreeRows.content(of: list(["a", "b"])))
    }

    // Rows scrolled out of view are searched only when the query found nothing on screen.
    func testOnlyAQueryThatFindsNothingAsksForHiddenRows() throws {
        var list = node(1, "AXOutline", [node(2, "AXRow", title: "visible")]); list["rows_not_visible"] = 40
        let text = "{}\nui_tree: " + (try json(node(0, "AXWindow", [list])))
        XCTAssertTrue(UITreeRows.missesHiddenRows(result: text, query: "elsewhere"))
        XCTAssertFalse(UITreeRows.missesHiddenRows(result: text, query: "visible"))
        XCTAssertFalse(UITreeRows.missesHiddenRows(result: text, query: nil))
    }

    func testRowsKeepTheIdsAndDropWhatSaysNothing() throws {
        // The id must be the one click_element accepts, so collapsing layout wrappers and echoed
        // text may shorten the list but never renumber it.
        let rows = try XCTUnwrap(UITreeRows.render(tree: try json(window)))
        XCTAssertEqual(rows, """
        - [ax_0] AXWindow "Apps"
          - [ax_2] AXButton "Create New App" [Press]
          - [ax_4] AXTextField (Address and search bar) = "https://api.slack.com/apps"
          - [ax_5] AXGroup "Your Apps"
            - [ax_6] AXLink "Bot" [Press]
        """)
    }

    func testQueryReturnsOnlyMatchesWithTheirAncestors() throws {
        // A Chrome window has hundreds of rows; asking for the one control is what keeps a
        // session from losing its context to tree dumps.
        let rows = try XCTUnwrap(UITreeRows.render(tree: try json(window), query: "ADDRESS | bot"))
        XCTAssertEqual(rows, """
        - [ax_0] AXWindow "Apps"
          - [ax_4] AXTextField (Address and search bar) = "https://api.slack.com/apps"
          - [ax_5] AXGroup "Your Apps"
            - [ax_6] AXLink "Bot" [Press]
        """)
        XCTAssertTrue(try XCTUnwrap(UITreeRows.render(tree: try json(window), query: "nothing-here")).contains("no element matches"))
    }

    func testALongTreeIsCutWithACountAndAWayForward() throws {
        let many = node(0, "AXWindow", title: "List", (1...40).map { node($0, "AXButton", title: "Item \($0)") })
        let rows = try XCTUnwrap(UITreeRows.render(tree: try json(many), maxElements: 10)).components(separatedBy: "\n")
        XCTAssertEqual(rows.count, 11)
        XCTAssertTrue(rows[9].contains("[ax_9]"))
        XCTAssertTrue(rows[10].contains("31 more element(s) not shown") && rows[10].contains("query"), rows[10])
    }

    func testOnlyTheTreePartOfAResultIsRewritten() throws {
        // The observation line carries the state token and the ocr line carries evidence; both
        // are parsed by callers and must pass through untouched. Anything that is not the
        // serialized tree is left alone too.
        let text = "{\"state_token\":\"t\"}\nui_tree: \(try json(window))\nocr: [{\"text\":\"x\"}]"
        let rewritten = UITreeRows.rewrite(result: text, maxElements: 250, query: "bot")
        XCTAssertTrue(rewritten.hasPrefix("{\"state_token\":\"t\"}\nui_tree:\n- [ax_0] AXWindow"))
        XCTAssertTrue(rewritten.hasSuffix("\nocr: [{\"text\":\"x\"}]"))
        XCTAssertFalse(rewritten.contains("Create New App"))
        XCTAssertEqual(UITreeRows.rewrite(result: "{}\nui_tree: tree", maxElements: 250, query: nil), "{}\nui_tree: tree")
        XCTAssertEqual(UITreeRows.rewrite(result: "no tree here", maxElements: 250, query: nil), "no tree here")
    }

    func testAControlWithANewStateIsListedAndNotCountedAsGone() {
        // "1 earlier row gone" next to the very row that changed sent callers looking for what had disappeared.
        let tree = { (value: String, extra: String) in #"{"id":"ax_0","role":"AXWindow","children":[{"id":"ax_1","role":"AXCheckBox","title":"Wi-Fi","value":"\#(value)"}\#(extra)]}"# }
        XCTAssertEqual(UITreeRows.changes(from: tree("0", ""), to: tree("1", "")), "- [ax_1] AXCheckBox \"Wi-Fi\" = \"1\"")
        XCTAssertEqual(UITreeRows.changes(from: tree("0", #",{"id":"ax_2","role":"AXButton","title":"Join"}"#), to: tree("1", "")),
                       "- [ax_1] AXCheckBox \"Wi-Fi\" = \"1\"\n1 earlier row(s) gone")
    }

    func testARowWithoutItsFieldContentKeepsWhatTheWindowSays() {
        // Rows go to the decision model when a query matched nothing; what someone typed must not.
        XCTAssertEqual(UITreeRows.withoutValue("- [ax_1] AXTextField \"Note\" = \"private\" #id"), "- [ax_1] AXTextField \"Note\" #id")
        XCTAssertEqual(UITreeRows.withoutValue("- [ax_2] AXStaticText = \"Saved\""), "- [ax_2] AXStaticText = \"Saved\"")
        XCTAssertEqual(UITreeRows.withoutValue("[a.1] textbox \"Note\" = \"a \"quoted\" thing\" read-only").contains("quoted"), false)
    }
}
