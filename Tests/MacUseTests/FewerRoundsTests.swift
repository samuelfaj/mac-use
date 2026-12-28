import CoreGraphics
import Foundation
import XCTest
@testable import MacUse

/// A round of the session's model takes seconds and a call here takes a fraction of one, so these
/// behaviors exist to save the caller a second call: name an app, wait here, find by meaning.
final class FewerRoundsTests: XCTestCase {
    private final class Scripted: ComputerUseToolBackend, @unchecked Sendable {
        private let lock = NSLock()
        private var log: [(name: String, arguments: [String: Any])] = []
        private let answer: @Sendable (String, [String: Any], Int) -> ComputerUseToolResult
        init(_ answer: @escaping @Sendable (String, [String: Any], Int) -> ComputerUseToolResult) { self.answer = answer }
        var calls: [(name: String, arguments: [String: Any])] { lock.withLock { log } }
        func invoke(name: String, arguments: [String: Any]) async -> ComputerUseToolResult {
            let earlier = lock.withLock { () -> Int in log.append((name, arguments)); return log.filter { $0.name == name }.count - 1 }
            return answer(name, arguments, earlier)
        }
    }

    private final class Model: JevTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [[String: Any]] = []
        private let answer: @Sendable (String, [String: Any], Int) -> [String: Any]
        init(_ answer: @escaping @Sendable (String, [String: Any], Int) -> [String: Any]) { self.answer = answer }
        var requests: [[String: Any]] { lock.withLock { seen } }
        var payload: String { String(decoding: (try? JSONSerialization.data(withJSONObject: requests, options: .withoutEscapingSlashes)) ?? Data(), as: UTF8.self) }
        func evaluate(_ request: [String: Any]) async throws -> [String: Any] {
            let index = lock.withLock { () -> Int in seen.append(request); return seen.count - 1 }
            let questions = request["questions"] as? [String: [String: Any]] ?? [:]
            return ["engine": "test-model", "answers": questions.reduce(into: [String: Any]()) { $0[$1.key] = answer($1.key, $1.value, index) }]
        }
    }

    private func handler(backend: any ComputerUseToolBackend = ComputerUseQueuedPassthroughBackend(), browser: any ComputerUseToolBackend = ComputerUseQueuedPassthroughBackend(),
                         input: any ComputerUseToolBackend = ComputerUseQueuedPassthroughBackend(), model: Model? = nil,
                         windows: @escaping @Sendable (String) -> [ComputerUseNativeWindow] = { _ in [] }) -> ManagedComputerUseMCP {
        let lock = FileManager.default.temporaryDirectory.appendingPathComponent("mac-use-tests-\(UUID().uuidString)/computer-use.lock")
        return ManagedComputerUseMCP(
            queue: ComputerUseHostQueue(lockURL: lock), backend: backend, jev: JevDecision(transport: model ?? Model { _, _, _ in [:] }), browser: browser,
            jevAvailable: { model != nil }, input: input, stopRequestCount: { 0 }, appWindows: windows)
    }

    private func call(_ handler: ManagedComputerUseMCP, _ name: String, _ arguments: [String: Any]) async throws -> (parts: [[String: Any]], text: String, isError: Bool) {
        let line = String(decoding: try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": arguments]]), as: UTF8.self)
        let reply = await handler.handle(line)
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(reply).utf8)) as? [String: Any])
        if let error = envelope["error"] as? [String: Any] { return ([], error["message"] as? String ?? "", true) }
        let result = try XCTUnwrap(envelope["result"] as? [String: Any]), parts = result["content"] as? [[String: Any]] ?? []
        return (parts, parts.compactMap { $0["text"] as? String }.joined(separator: "\n"), result["isError"] as? Bool ?? false)
    }

    private func page(_ rows: String, elements: [[String: Any]]? = nil, matches: Int? = nil) -> ComputerUseToolResult {
        var object: [String: Any] = ["ok": true, "url": "https://example.test/job", "title": "Job", "rows": rows]
        if let elements { object["elements"] = elements }
        if let matches { object["matches"] = matches }
        return ComputerUseToolResult(text: String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self))
    }

    // MARK: apps by name

    func testAReadTakesTheNameOfTheAppAndSaysWhichWindowItMeant() async throws {
        // Every native task started with a list_windows round, and 16 of them passed a name and got an empty list.
        let window = { (id: UInt32, title: String) in ComputerUseNativeWindow(target: .init(pid: 42, windowID: id), title: title) }
        let backend = Scripted { name, _, _ in ComputerUseToolResult(text: name) }
        let named = handler(backend: backend, windows: { $0 == "Notes" ? [window(7, "Shopping"), window(8, "Ideas")] : [] })
        let read = try await call(named, "screenshot", ["target_app": "Notes"])
        XCTAssertFalse(read.isError, read.text)
        XCTAssertEqual(backend.calls.last?.arguments["target_window_id"] as? Int, 7, "the app's focused window comes first")
        XCTAssertTrue(read.text.contains("8 \"Ideas\""), "the others are named, in case one of them was meant")
        // A name that fits nothing is an error with what there is, not an empty success.
        let missing = try await call(named, "screenshot", ["target_app": "Nots"])
        XCTAssertTrue(missing.isError)
        // An action still needs the exact window.
        let action = try await call(named, "click_element", ["target_app": "Notes", "element_id": "ax_1", "expected_state_token": "t"])
        XCTAssertNil(backend.calls.last { $0.name == "click_element" }?.arguments["target_window_id"], action.text)
    }

    // MARK: waiting

    func testWaitingEndsWhenTheTextArrivesAndReturnsWhatChanged() async throws {
        // 129 sleeps between calls added up to 39 minutes; most of what they waited for came sooner.
        let browser = Scripted { [self] _, arguments, count in
            if arguments["changes"] != nil { return ComputerUseToolResult(text: "changes: 3 files ready") }
            return page(count < 2 ? "Working…\n[a.0] button \"Stop\"" : "3 files ready")
        }
        let done = try await call(handler(browser: browser), "wait_for", ["browser": true, "text": "files ready|failed", "text_gone": "stop"])
        XCTAssertTrue(done.text.contains("\"met\":true"), done.text)
        XCTAssertTrue(done.text.contains("changes: 3 files ready"), "the caller must not have to read the page again")
        let looks = browser.calls.filter { $0.arguments["changes"] == nil }
        XCTAssertEqual(looks.count, 3)
        XCTAssertTrue(looks.allSatisfy { $0.arguments["peek"] as? Bool == true }, "a look the caller never sees must not count as its last read")

        let late = try await call(handler(browser: Scripted { [self] _, _, _ in page("Working…") }), "wait_for", ["browser": true, "text": "ready", "timeout_seconds": 0])
        XCTAssertFalse(late.isError, "running out of time is an answer, not a failure")
        XCTAssertTrue(late.text.contains("\"met\":false") && late.text.contains("\"unmet\":[\"text\"]"), late.text)
    }

    func testWaitingOnAWindowStopsWhenItIsGoneUnlessThatIsWhatWasAwaited() async throws {
        let gone = Scripted { _, arguments, _ in
            let wanted = (arguments["expect"] as? [String: Any])?["window_exists"] as? Bool
            return ComputerUseToolResult(text: #"{"result":"x","checks":[{"check":"window_exists","result":"\#(wanted == false ? "pass" : "fail")"},{"check":"text","result":"unknown"}]}"#)
        }
        let target: [String: Any] = ["target_pid": 42, "target_window_id": 7]
        let text = try await call(handler(input: gone), "wait_for", target.merging(["text": "Done"]) { old, _ in old })
        XCTAssertTrue(text.text.contains("the window is gone"), text.text)
        XCTAssertEqual(gone.calls.count, 1, "no later look can find text in a window that closed")
        let closing = Scripted { _, _, _ in ComputerUseToolResult(text: #"{"checks":[{"check":"window_exists","result":"pass"}]}"#) }
        let closed = try await call(handler(input: closing), "wait_for", target.merging(["window_exists": false]) { old, _ in old })
        XCTAssertTrue(closed.text.contains("\"met\":true"), closed.text)
    }

    func testABusyBrowserDoesNotHoldAWaitPastTheTimeOfItsClient() async throws {
        // Another session can hold the extension for 30 s. A look gets a few seconds, and one that got no
        // answer is a look that saw nothing, not the end of the wait.
        let browser = Scripted { [self] _, arguments, count in
            if arguments["changes"] != nil { return ComputerUseToolResult(text: "") }
            return count == 0 ? ComputerUseToolResult(text: "Chrome bridge timed out. Check the tab before retrying an action.", isError: true) : page("Ready")
        }
        let result = try await call(handler(browser: browser), "wait_for", ["browser": true, "text": "ready"])
        XCTAssertTrue(result.text.contains("\"met\":true"), result.text)
        XCTAssertTrue(browser.calls.allSatisfy { ($0.arguments["wait_seconds"] as? Double ?? 40) <= WaitFor.lookSeconds })
        XCTAssertLessThanOrEqual(WaitFor.maximumSeconds + 2 * WaitFor.lookSeconds, 60)
    }

    func testCriteriaAreAskedOnlyOnceTheCheapConditionsHold() async throws {
        // Each question costs money and half a second; the text decides first, for free.
        let model = Model { _, _, _ in ["noul": 0.6] }
        let browser = Scripted { [self] _, arguments, count in arguments["changes"] != nil ? ComputerUseToolResult(text: "") : page(count == 0 ? "Uploading" : "5 files", elements: []) }
        let result = try await call(handler(browser: browser, model: model), "wait_for", ["browser": true, "text": "files", "criteria": ["The upload is complete"]])
        XCTAssertTrue(result.text.contains("\"met\":true"), "more likely than not is enough to come back and look: \(result.text)")
        XCTAssertEqual(model.requests.count, 1)
        let keyless = try await call(handler(browser: browser), "wait_for", ["browser": true, "criteria": ["x"]])
        XCTAssertTrue(keyless.isError)
        XCTAssertTrue(keyless.text.contains("OPENROUTER_API_KEY"))
    }

    func testAWaitWithoutAConditionOrPastTheClientLimitIsRefused() throws {
        for arguments in [[:], ["timeout_seconds": 5], ["text": " "], ["text": "x", "timeout_seconds": 51], ["text": "x", "timeout_seconds": true],
                          ["browser": true, "window_exists": true], ["url_contains": "x"], ["stable": 1.5],
                          ["window_exists": false, "text": "Saved"], ["window_exists": false, "target_window_id": 7, "title_contains": "Draft"]] as [[String: Any]] {
            XCTAssertThrowsError(try WaitFor.seconds(arguments), "\(arguments)")
        }
        XCTAssertEqual(try WaitFor.seconds(["text": "x"]), WaitFor.defaultSeconds)
        XCTAssertEqual(WaitFor.unmet(rows: "Total: 3", title: "Cart", url: "https://a.test/cart?id=1",
                                     ["text": "total", "text_gone": "loading", "title_contains": "Cart", "url_contains": "/cart"]), [])
        let stillness = WaitFor.Stillness()
        XCTAssertFalse(stillness.holds("a"))
        XCTAssertFalse(stillness.holds("a"), "one equal look is not a page at rest")
    }

    func testACancelledOrAbandonedWaitEndsAndTheOtherCallsKeepTheirOrder() async throws {
        // The loop read one line, answered it, then read the next: a cancellation sat unread behind the
        // very call it was meant to stop, and a client that died left run_subtask clicking.
        final class Output: @unchecked Sendable {
            private let lock = NSLock()
            private var lines: [String] = []
            func add(_ line: String) { lock.withLock { lines.append(line) } }
            var all: [String] { lock.withLock { lines } }
        }
        let output = Output()
        let requests = SerialRequests(handle: { line in
            if line.contains("wait_for") { try? await Task.sleep(nanoseconds: 20_000_000_000) }
            return line.contains("wait_for") ? "waited" : line.contains("first") ? "first" : "second"
        }, write: { output.add($0) })
        func line(_ id: Int, _ tool: String) -> String { #"{"jsonrpc":"2.0","id":\#(id),"method":"tools/call","params":{"name":"\#(tool)"}}"# }
        let start = Date()
        requests.receive(line(1, "wait_for"))
        requests.receive(line(2, "first"))
        requests.receive(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}"#)
        requests.receive(line(3, "second"))
        requests.receive(line(4, "wait_for"))
        requests.receive(line(5, "second"))
        await requests.finish()
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        XCTAssertEqual(output.all, ["first", "second", "second"], "ordinary calls are answered even when the client closed its side")
    }

    func testAWaitGoesOnWhenTheDecisionModelMissesALook() async throws {
        // One dropped connection ended the whole wait with an error, in a page only: in a window it went on.
        final class Flaky: JevTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            private let failures: [JevDecisionError]
            init(_ failures: [JevDecisionError]) { self.failures = failures }
            var asked: Int { lock.withLock { count } }
            func evaluate(_ request: [String: Any]) async throws -> [String: Any] {
                let index = lock.withLock { count += 1; return count - 1 }
                if index < failures.count { throw failures[index] }
                return ["engine": "test-model", "answers": ["c0": ["noul": 0.97]]]
            }
        }
        let browser = Scripted { [self] _, _, _ in page("report ready", elements: []) }
        func wait(_ model: Flaky, seconds: Double) async throws -> (parts: [[String: Any]], text: String, isError: Bool) {
            let lock = FileManager.default.temporaryDirectory.appendingPathComponent("mac-use-tests-\(UUID().uuidString)/computer-use.lock")
            let handler = ManagedComputerUseMCP(queue: ComputerUseHostQueue(lockURL: lock), backend: ComputerUseQueuedPassthroughBackend(), jev: JevDecision(transport: model), browser: browser,
                                                jevAvailable: { true }, input: ComputerUseQueuedPassthroughBackend(), stopRequestCount: { 0 }, appWindows: { _ in [] })
            return try await call(handler, "wait_for", ["browser": true, "criteria": ["The report is ready"], "timeout_seconds": seconds])
        }
        for failure in [JevDecisionError.unavailable("Decision request failed (timed out)"), .invalidResponse] {
            let once = Flaky([failure])
            let met = try await wait(once, seconds: 5)
            XCTAssertTrue(met.text.contains(#""met":true"#), met.text)
            XCTAssertEqual(once.asked, 2)
        }
        let never = try await wait(Flaky(Array(repeating: .unavailable("Decision request failed (timed out)"), count: 9)), seconds: 1)
        XCTAssertTrue(never.text.contains(#""met":false"#) && never.text.contains("timed out"), "the caller learns that it was not the page: \(never.text)")
        // A key that is not valid will not be valid in a second.
        let refused = Flaky([.rejected("HTTP 401"), .rejected("HTTP 401")])
        let ended = try await wait(refused, seconds: 5)
        XCTAssertTrue(ended.isError && ended.text.contains("HTTP 401"), ended.text)
        XCTAssertEqual(refused.asked, 1)
    }

    // MARK: meaning

    private func pick(_ wanted: String) -> Model {
        Model { _, question, _ in
            let criteria = question["criteria"] as? [String: String] ?? [:]
            let choice = criteria.first { $0.value.contains(wanted) }?.key ?? "NONE"
            return ["choice": choice, "probabilities": criteria.mapValues { _ in 0.0 }.merging([choice: 0.95]) { _, new in new }, "confidence": 0.95]
        }
    }

    func testAQueryWithNoMatchIsTriedByMeaningAndSendsNoFieldContents() async throws {
        // One query in six found nothing, mostly because the page says it in another language.
        let rows = "Olá, Ana\n[a.0] textbox \"Nome\" = \"private value\"\n[a.1] button \"Salvar\""
        let browser = Scripted { [self] _, arguments, _ in
            guard arguments["query"] == nil else { return page("no row matches the query", matches: 0) }
            // The real tool answers in lines unless it is asked for elements, and counts the page as read unless told not to.
            return arguments["elements"] != nil && arguments["peek"] != nil ? page(rows) : ComputerUseToolResult(text: "{}\nrows:\n" + rows)
        }
        let model = pick("Salvar")
        for (tool, arguments) in [("browser_snapshot", ["query": "save"]), ("browser_open", ["url": "https://a.test", "query": "save"])] {
            let found = try await call(handler(browser: browser, model: model), tool, arguments)
            XCTAssertTrue(found.text.contains("closest in meaning, chosen by test-model"), found.text)
            XCTAssertTrue(found.text.contains("[a.1] button \"Salvar\""))
        }
        XCTAssertFalse(model.payload.contains("private value"))

        let tree = #"{"id":"ax_0","role":"AXWindow","children":[{"id":"ax_1","role":"AXTextField","title":"Nome","value":"private value"},{"id":"ax_2","role":"AXButton","title":"Salvar"}]}"#
        let backend = Scripted { _, _, _ in ComputerUseToolResult(text: #"{"state_token":"t"}"# + "\nui_tree: " + tree) }
        let target: [String: Any] = ["target_pid": 42, "target_window_id": 7]
        let native = pick("Salvar")
        let read = try await call(handler(backend: backend, model: native), "get_ui_tree", target.merging(["query": "save"]) { old, _ in old })
        XCTAssertTrue(read.text.contains("- [ax_2] AXButton \"Salvar\""), read.text)
        XCTAssertFalse(native.payload.contains("private value"))
        // A query that matches, and one without a key, cost no question.
        _ = try await call(handler(backend: backend, model: native), "get_ui_tree", target.merging(["query": "salvar"]) { old, _ in old })
        XCTAssertEqual(native.requests.count, 1)
        let keyless = try await call(handler(backend: backend), "get_ui_tree", target.merging(["query": "save"]) { old, _ in old })
        XCTAssertTrue(keyless.text.contains(UITreeRows.noMatch))
        let nothing = try await call(handler(backend: backend, model: pick("nowhere")), "get_ui_tree", target.merging(["query": "wallet"]) { old, _ in old })
        XCTAssertTrue(nothing.text.contains(UITreeRows.noMatch), "nothing close is still nothing")
    }

    // MARK: batches

    func testABatchHandsOnTheImageOfItsLastStep() async throws {
        // Acting and looking in one call returned the text of the screenshot and dropped the picture.
        let backend = Scripted { name, _, _ in
            name == "screenshot" ? ComputerUseToolResult(content: [.text("{}"), .image(data: "QUJD", mimeType: "image/png")]) : ComputerUseToolResult(text: "ok")
        }
        let target: [String: Any] = ["target_pid": 42, "target_window_id": 7]
        let result = try await call(handler(backend: backend), "run_steps", ["steps": [
            ["tool": "click_element", "arguments": target.merging(["expected_state_token": "t", "element_id": "ax_1"]) { old, _ in old }],
            ["tool": "screenshot", "arguments": target],
        ]])
        XCTAssertEqual(result.parts.compactMap { $0["data"] as? String }, ["QUJD"])
    }

    // MARK: browser replies

    func testPageRowsAreNotEscapedIntoTheJSONButStayStructuredForThisServer() throws {
        let reply: [String: Any] = ["id": "x", "ok": true, "ready": true, "settled": false, "settle_ms": 9, "url": "https://a.test/b", "changes": "[a.0] button \"Save\"\nDone"]
        XCTAssertEqual(try ChromeProfileComputerUseBackend.text(reply, structured: false),
                       #"{"ok":true,"settled":false,"url":"https://a.test/b"}"# + "\nchanges:\n[a.0] button \"Save\"\nDone")
        let whole = try ChromeProfileComputerUseBackend.text(reply, structured: true)
        XCTAssertEqual((try JSONSerialization.jsonObject(with: Data(whole.utf8)) as? [String: Any])?["changes"] as? String, "[a.0] button \"Save\"\nDone")
    }
}
