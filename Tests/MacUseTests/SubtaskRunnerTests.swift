import Foundation
import XCTest
@testable import MacUse

private final class FakeBackend: ComputerUseToolBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var trees: [String]
    private var observed = 0
    private(set) var calls: [(name: String, arguments: [String: Any])] = []
    var mutationText = #"{"settle_ms":42,"settled":true}"#
    var mutationError = false
    /// What the real backend adds to an answer as a part of its own.
    var mutationNote: String?

    init(trees: [String]) { self.trees = trees }

    var mutations: [(name: String, arguments: [String: Any])] { calls.filter { $0.name != "get_ui_tree" } }

    func invoke(name: String, arguments: [String: Any]) async -> ComputerUseToolResult {
        let tree: String? = lock.withLock {
            calls.append((name, arguments))
            guard name == "get_ui_tree" else { return nil }
            defer { observed += 1 }
            return trees[min(observed, trees.count - 1)]
        }
        if let tree { return ComputerUseToolResult(text: tree) }
        return ComputerUseToolResult(content: [.text(mutationText)] + (mutationNote.map { [.text($0)] } ?? []), isError: mutationError)
    }
}

private final class FakeTransport: JevTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let script: @Sendable ([String: Any], Int) -> [String: Any]
    private let beside: @Sendable ([String: Any]) -> [String: Any]
    /// The questions for a next step, in order; what is asked beside them comes in any order.
    private(set) var requests: [[String: Any]] = []
    private(set) var besides: [[String: Any]] = []

    init(beside: @escaping @Sendable ([String: Any]) -> [String: Any] = { _ in ["answers": [String: Any]()] },
         _ script: @escaping @Sendable ([String: Any], Int) -> [String: Any]) {
        self.beside = beside
        self.script = script
    }

    func evaluate(_ request: [String: Any]) async throws -> [String: Any] {
        let questions = (request["questions"] as? [String: Any])?.keys.sorted() ?? []
        if !questions.contains("next") || questions == ["next", "once_0", "verify_0"] {
            lock.withLock { besides.append(request) }
            return beside(request)
        }
        let index = lock.withLock { () -> Int in
            requests.append(request)
            return requests.count - 1
        }
        return script(request, index)
    }

    var requestText: String {
        (requests + besides).compactMap { try? JSONSerialization.data(withJSONObject: $0) }
            .compactMap { String(data: $0, encoding: .utf8) }.joined()
    }
}

private final class SleepLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UInt64] = []
    func add(_ value: UInt64) { lock.lock(); values.append(value); lock.unlock() }
    var all: [UInt64] { lock.lock(); defer { lock.unlock() }; return values }
}

private final class StopRequestSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int]
    init(_ values: [Int]) { self.values = values }
    func next() -> Int {
        lock.lock(); defer { lock.unlock() }
        return values.count > 1 ? values.removeFirst() : values[0]
    }
}

private func answer(
    _ request: [String: Any], _ operation: String, target: String? = nil, input: String? = nil,
    submit: String = "NONE", hotkey: String? = nil, verify: Double = 0.97, constraint: Double = 0.97,
    then: [String] = [], thenConfidence: Double = 0.95, confidence: Double = 0.95, enterSends: Double = 0.02, commands: Double? = 0.02, again: Double? = 0.02, once: Double? = 0.02, effect: Double? = 0.98,
    every: Double? = 0.02
) -> [String: Any] {
    let questions = request["questions"] as? [String: [String: Any]] ?? [:]
    func choice(_ name: String, _ selected: String?) -> [String: Any]? {
        guard let selected, let criteria = questions[name]?["criteria"] as? [String: Any] else { return nil }
        let others = criteria.keys.filter { $0 != selected }
        var probabilities = Dictionary(uniqueKeysWithValues: others.map { ($0, 0.05 / Double(max(others.count, 1))) })
        probabilities[selected] = others.isEmpty ? 1 : 0.95
        return ["choice": selected, "confidence": confidence, "probabilities": probabilities]
    }
    var answers: [String: Any] = ["constraint_ok": ["noul": constraint]]
    switch operation {
    case "CLICK": answers["next"] = choice("next", target)
    case "SET_VALUE": answers["next"] = choice("next", "\(target ?? "")=\(input ?? "")")
    case "HOTKEY": answers["next"] = choice("next", "hotkey \(hotkey ?? "")")
    default: answers["next"] = choice("next", operation)
    }
    answers["submit"] = choice("submit", submit)
    answers["field"] = choice("field", target ?? "NONE")
    for name in questions.keys where name.hasPrefix("verify_") { answers[name] = ["noul": verify] }
    if questions["enter_sends"] != nil { answers["enter_sends"] = ["noul": enterSends] }
    if questions["commands"] != nil, let commands { answers["commands"] = ["noul": commands] }
    if questions["repeat"] != nil, let again { answers["repeat"] = ["noul": again] }
    for name in questions.keys where name.hasPrefix("once_") { if let once { answers[name] = ["noul": once] } }
    if questions["effect"] != nil, let effect { answers["effect"] = ["noul": effect] }
    if questions["every"] != nil, let every { answers["every"] = ["noul": every] }
    for (index, step) in then.enumerated() where questions["then_\(index + 2)"] != nil {
        answers["then_\(index + 2)"] = ["choice": step, "confidence": thenConfidence, "probabilities": [step: thenConfidence]]
    }
    return ["answers": answers]
}

/// What each field of a form needs, by its label: a source, "OTHER", or how likely a box has to be pressed.
/// A pair gives the confidence too. Fields that are not named are kept.
private func form(_ request: [String: Any], _ needs: [String: Any], last: String = "NONE") -> [String: Any] {
    func choice(_ value: Any) -> [String: Any] {
        let (choice, confidence) = value as? (String, Double) ?? (value as? String ?? "KEEP", 0.97)
        return ["choice": choice, "confidence": confidence, "probabilities": [choice: confidence]]
    }
    var answers: [String: Any] = [:]
    for (name, question) in request["questions"] as? [String: [String: Any]] ?? [:] {
        let need = needs.first { (question["instructions"] as? String ?? "").contains("\"\($0.key)\"") }?.value
        if name == "last" { answers[name] = choice(last) }
        else if question["type"] as? String == "noul" { answers[name] = ["noul": need as? Double ?? 0.02] }
        else { answers[name] = choice(need ?? "KEEP") }
    }
    return ["answers": answers]
}

final class SubtaskRunnerTests: XCTestCase {
    private let target = ComputerUseNativeHostTarget(pid: 42, windowID: 7)

    private func observation(token: String, children: [[String: Any]], ocr: String? = nil,
                             userActivity: String = "none") -> String {
        let header: [String: Any] = [
            "state_token": token, "user_activity": userActivity, "is_minimized": false, "is_on_screen": true,
            "permissions": ["accessibility": true],
        ]
        let tree: [String: Any] = ["id": "ax_0", "role": "AXWindow", "title": "Form", "children": children]
        func json(_ object: Any) -> String {
            String(data: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), encoding: .utf8)!
        }
        return json(header) + "\nui_tree: " + json(tree) + (ocr.map { "\nocr: " + json([$0]) } ?? "")
    }

    private func field(_ id: String, _ title: String, value: String = "") -> [String: Any] {
        ["id": id, "role": "AXTextField", "title": title, "value": value, "enabled": true]
    }

    private func button(_ id: String, _ title: String) -> [String: Any] {
        ["id": id, "role": "AXButton", "title": title, "enabled": true]
    }

    private func runner(
        _ backend: any ComputerUseToolBackend, _ transport: FakeTransport, sleeps: SleepLog = SleepLog(),
        stopRequestCount: @escaping @Sendable () -> Int = { 0 }
    ) -> SubtaskRunner {
        let lock = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-use-tests-\(UUID().uuidString)/computer-use.lock")
        return SubtaskRunner(
            backend: backend, transport: transport, queue: ComputerUseHostQueue(lockURL: lock),
            sleep: { sleeps.add($0) }, stopRequestCount: stopRequestCount)
    }

    private func subtask(_ extra: [String: Any] = [:]) throws -> Subtask {
        var object: [String: Any] = ["goal": "Fill in the form", "verification": ["Name field shows the name"]]
        object.merge(extra) { _, new in new }
        return try Subtask.parse(object)
    }

    func testCompletesInTwoStepsAndNeverLeaksSecret() async throws {
        let backend = FakeBackend(trees: [
            observation(token: "t0", children: [field("ax_1", "Password"), button("ax_2", "Save")], ocr: "Enter password"),
            observation(token: "t1", children: [field("ax_1", "Password", value: "hunter2"), button("ax_2", "Save")]),
        ])
        let transport = FakeTransport { request, index in
            index == 0 ? answer(request, "SET_VALUE", target: "ax_1", input: "input_0", submit: "ENTER")
                : answer(request, "DONE")
        }
        let task = try subtask(["inputs": ["password": "hunter2"], "secret_inputs": ["password"]])
        let result = await runner(backend, transport).run(target: target, subtask: task, dryRun: false)
        XCTAssertEqual(result["status"] as? String, "SUBTASK_COMPLETE")
        XCTAssertEqual(result["actions_taken"] as? Int, 1)
        let mutation = try XCTUnwrap(backend.mutations.first)
        XCTAssertEqual(mutation.name, "set_value")
        XCTAssertEqual(mutation.arguments["value"] as? String, "hunter2")
        XCTAssertEqual(mutation.arguments["element_id"] as? String, "ax_1")
        XCTAssertEqual(mutation.arguments["submit_key"] as? String, "ENTER")
        XCTAssertEqual(mutation.arguments["expected_state_token"] as? String, "t0")
        XCTAssertEqual(transport.requests.count, 2)
        XCTAssertFalse(transport.requestText.contains("hunter2"), "secret reached the model")
        let output = String(data: try JSONSerialization.data(withJSONObject: result), encoding: .utf8)!
        XCTAssertFalse(output.contains("hunter2"), "secret reached the result")
        let history = try XCTUnwrap(result["history"] as? [[String: Any]])
        XCTAssertEqual(history.first?["settle_ms"] as? Int, 42)
        XCTAssertEqual(history.first?["input_key"] as? String, "password")
        XCTAssertEqual(mutation.arguments["allowed_risks"] as? [String], [])
        XCTAssertEqual(history.first?["state_changed"] as? Bool, true)
    }

    func testRiskyControlIsWithheldAndForgedChoiceIsNotExecuted() async throws {
        let backend = FakeBackend(trees: [observation(token: "t0", children: [button("ax_1", "Save"), button("ax_2", "Delete")])])
        let transport = FakeTransport { request, _ in answer(request, "CLICK", target: "ax_2") }
        let result = await runner(backend, transport).run(target: target, subtask: try subtask(), dryRun: false)
        let request = try XCTUnwrap(transport.requests.first)
        let offered = try XCTUnwrap((request["questions"] as? [String: [String: Any]])?["next"]?["criteria"] as? [String: String])
        XCTAssertEqual(offered.keys.filter { $0.hasPrefix("ax_") }, ["ax_1"])
        XCTAssertFalse(transport.requestText.contains("Delete"))
        XCTAssertEqual(result["status"] as? String, "NEEDS_AGENT")
        XCTAssertEqual(result["reason"] as? String, "invalid decision")
        XCTAssertTrue(backend.mutations.isEmpty)
    }

    func testRiskyControlIsOfferedOnlyWhenTheCategoryIsAllowed() async throws {
        let backend = FakeBackend(trees: [observation(token: "t0", children: [button("ax_1", "Delete draft")])])
        let transport = FakeTransport { request, index in
            index == 0 ? answer(request, "CLICK", target: "ax_1") : answer(request, "DONE")
        }
        let task = try subtask(["allowed_risks": ["delete"]])
        let result = await runner(backend, transport).run(target: target, subtask: task, dryRun: false)
        XCTAssertEqual(result["status"] as? String, "SUBTASK_COMPLETE")
        XCTAssertEqual(backend.mutations.first?.name, "click_element")
    }

    func testNeedsInputReturnsFieldDetailsAndOptions() async throws {
        let popup: [String: Any] = [
            "id": "ax_3", "role": "AXPopUpButton", "title": "Country", "value": "", "enabled": true,
            "children": [["role": "AXMenuItem", "title": "Brazil"], ["role": "AXMenuItem", "title": "Chile"]],
        ]
        let backend = FakeBackend(trees: [observation(token: "t0", children: [popup])])
        let transport = FakeTransport { request, _ in answer(request, "NEEDS_INPUT", target: "ax_3") }
        let result = await runner(backend, transport).run(target: target, subtask: try subtask(), dryRun: false)
        XCTAssertEqual(result["status"] as? String, "NEEDS_INPUT")
        let info = try XCTUnwrap(result["needs_input"] as? [String: Any])
        XCTAssertEqual(info["element_id"] as? String, "ax_3")
        XCTAssertEqual(info["role"] as? String, "AXPopUpButton")
        XCTAssertEqual(info["name"] as? String, "Country")
        XCTAssertEqual(info["options"] as? [String], ["Brazil", "Chile"])
        XCTAssertTrue(backend.mutations.isEmpty)
    }

    func testNeedsInputIsNotOfferedWithoutTextLikeElements() async throws {
        let backend = FakeBackend(trees: [observation(token: "t0", children: [button("ax_1", "Save")])])
        let transport = FakeTransport { request, _ in answer(request, "BLOCKED") }
        _ = await runner(backend, transport).run(target: target, subtask: try subtask(["inputs": ["name": "Ann"]]), dryRun: false)
        let questions = try XCTUnwrap(transport.requests.first?["questions"] as? [String: [String: Any]])
        let steps = try XCTUnwrap(questions["next"]?["criteria"] as? [String: Any])
        XCTAssertFalse(steps.keys.contains { $0.contains("=") })
        XCTAssertNil(steps["NEEDS_INPUT"])
        XCTAssertNil(questions["submit"])
        XCTAssertNotNil(steps["hotkey MOD+S"])
    }

    func testDryRunPlansWithoutMutating() async throws {
        let backend = FakeBackend(trees: [observation(token: "t0", children: [button("ax_1", "Save")])])
        let transport = FakeTransport { request, _ in answer(request, "CLICK", target: "ax_1") }
        let result = await runner(backend, transport).run(target: target, subtask: try subtask(), dryRun: true)
        XCTAssertEqual(result["status"] as? String, "DRY_RUN")
        let planned = try XCTUnwrap(result["planned_action"] as? [String: Any])
        XCTAssertEqual(planned["action"] as? String, "CLICK")
        XCTAssertEqual(planned["target"] as? String, "ax_1")
        XCTAssertTrue(backend.mutations.isEmpty)
        XCTAssertEqual(result["actions_taken"] as? Int, 0)
    }

    func testBudgetStopsTheLoop() async throws {
        let backend = FakeBackend(trees: (0...3).map { observation(token: "t\($0)", children: [button("ax_1", "Next"), text("ax_2", "Page \($0)")]) })
        let transport = FakeTransport { request, _ in answer(request, "CLICK", target: "ax_1", again: 0.9) }
        let result = await runner(backend, transport).run(
            target: target, subtask: try subtask(["max_actions": 2]), dryRun: false)
        XCTAssertEqual(result["status"] as? String, "NEEDS_AGENT")
        XCTAssertEqual(result["reason"] as? String, "action budget reached")
        XCTAssertEqual(backend.mutations.count, 2)
    }

    func testBlockedAfterActionIsRecheckedWhenTheScreenChanged() async throws {
        let first = observation(token: "t0", children: [button("ax_1", "Next")])
        let second = observation(token: "t1", children: [button("ax_1", "Next"), field("ax_2", "Status", value: "loading")])
        let third = observation(token: "t2", children: [button("ax_1", "Next"), field("ax_2", "Status", value: "loaded")])
        let backend = FakeBackend(trees: [first, second, third])
        let transport = FakeTransport { request, index in
            switch index {
            case 0: return answer(request, "CLICK", target: "ax_1")
            case 1: return answer(request, "BLOCKED")
            default: return answer(request, "DONE")
            }
        }
        let sleeps = SleepLog()
        let result = await runner(backend, transport, sleeps: sleeps).run(target: target, subtask: try subtask(), dryRun: false)
        XCTAssertEqual(result["status"] as? String, "SUBTASK_COMPLETE")
        XCTAssertEqual(transport.requests.count, 3)
        XCTAssertEqual(sleeps.all, [1_000_000_000])
    }

    func testBlockedAfterActionStaysBlockedWhenTheScreenIsUnchanged() async throws {
        let tree = observation(token: "t0", children: [button("ax_1", "Next")])
        let backend = FakeBackend(trees: [tree])
        let transport = FakeTransport { request, index in
            index == 0 ? answer(request, "CLICK", target: "ax_1") : answer(request, "BLOCKED")
        }
        let result = await runner(backend, transport).run(target: target, subtask: try subtask(), dryRun: false)
        XCTAssertEqual(result["status"] as? String, "BLOCKED")
        XCTAssertEqual(transport.requests.count, 2)
    }

    func testInvalidAnswerIsRetriedOnceThenGivesUp() async throws {
        let tree = observation(token: "t0", children: [button("ax_1", "Save")])
        let retried = FakeTransport { request, index in
            index == 0 ? ["answers": [String: Any]()] : answer(request, "DONE")
        }
        let ok = await runner(FakeBackend(trees: [tree]), retried).run(target: target, subtask: try subtask(), dryRun: false)
        XCTAssertEqual(ok["status"] as? String, "SUBTASK_COMPLETE")
        XCTAssertEqual(retried.requests.count, 2)

        let broken = FakeTransport { _, _ in ["answers": [String: Any]()] }
        let failed = await runner(FakeBackend(trees: [tree]), broken).run(target: target, subtask: try subtask(), dryRun: false)
        XCTAssertEqual(failed["status"] as? String, "NEEDS_AGENT")
        XCTAssertEqual(failed["reason"] as? String, "invalid decision")
        XCTAssertEqual(broken.requests.count, 2)
    }

    func testDoneNeedsEveryVerificationCriterion() async throws {
        let backend = FakeBackend(trees: [observation(token: "t0", children: [button("ax_1", "Save")])])
        let transport = FakeTransport { request, _ in answer(request, "DONE", verify: 0.5) }
        let result = await runner(backend, transport).run(target: target, subtask: try subtask(), dryRun: false)
        XCTAssertEqual(result["status"] as? String, "NEEDS_AGENT")
        XCTAssertTrue((result["reason"] as? String)?.contains("Name field shows the name") == true)
    }

    func testViolatedConstraintStopsBeforeActing() async throws {
        let backend = FakeBackend(trees: [observation(token: "t0", children: [button("ax_1", "Save")])])
        let transport = FakeTransport { request, _ in answer(request, "CLICK", target: "ax_1", constraint: 0.2) }
        let result = await runner(backend, transport).run(
            target: target, subtask: try subtask(["constraints": ["Do not touch Save"]]), dryRun: false)
        XCTAssertEqual(result["status"] as? String, "NEEDS_AGENT")
        XCTAssertTrue(backend.mutations.isEmpty)
    }

    func testMarginGateAndHotkeyExecution() async throws {
        let backend = FakeBackend(trees: [observation(token: "t0", children: [button("ax_1", "Save")])])
        let hotkey = FakeTransport { request, index in
            index == 0 ? answer(request, "HOTKEY", hotkey: "MOD+S") : answer(request, "DONE")
        }
        let done = await runner(backend, hotkey).run(target: target, subtask: try subtask(), dryRun: false)
        XCTAssertEqual(done["status"] as? String, "SUBTASK_COMPLETE")
        XCTAssertEqual(backend.mutations.first?.name, "menu_shortcut")
        XCTAssertEqual(backend.mutations.first?.arguments["chord"] as? String, "MOD+S")

        let gated = FakeBackend(trees: [observation(token: "t0", children: [button("ax_1", "Save")])])
        let strict = FakeTransport { request, _ in answer(request, "CLICK", target: "ax_1") }
        let blocked = await runner(gated, strict).run(
            target: target, subtask: try subtask(["min_margin": 0.99]), dryRun: false)
        XCTAssertEqual(blocked["status"] as? String, "NEEDS_AGENT")
        XCTAssertTrue(gated.mutations.isEmpty)
    }

    func testBackendErrorAndHumanActivityStopTheLoop() async throws {
        let backend = FakeBackend(trees: [observation(token: "t0", children: [button("ax_1", "Save")])])
        backend.mutationError = true
        backend.mutationText = "native computer-use error: human_activity"
        let transport = FakeTransport { request, _ in answer(request, "CLICK", target: "ax_1") }
        let result = await runner(backend, transport).run(target: target, subtask: try subtask(), dryRun: false)
        XCTAssertEqual(result["status"] as? String, "NEEDS_AGENT")
        XCTAssertEqual(result["reason"] as? String, "user took control")

        let busy = observation(token: "t0", children: [button("ax_1", "Save")])
            .replacingOccurrences(of: #""user_activity":"none""#, with: #""user_activity":"human""#)
        let stopped = await runner(FakeBackend(trees: [busy]), transport).run(target: target, subtask: try subtask(), dryRun: false)
        XCTAssertEqual(stopped["reason"] as? String, "user took control")
        XCTAssertTrue(transport.requests.count == 1)
    }

    func testUnknownUserActivityCompletesButHumanStops() async throws {
        // "unknown" is the input monitor warming up, so the runner must keep observing and finish the subtask.
        let unknownBackend = FakeBackend(trees: [
            observation(token: "t0", children: [button("ax_1", "Save")], userActivity: "unknown"),
        ])
        let transport = FakeTransport { request, index in
            index == 0 ? answer(request, "CLICK", target: "ax_1") : answer(request, "DONE")
        }
        let completed = await runner(unknownBackend, transport).run(target: target, subtask: try subtask(), dryRun: false)
        XCTAssertEqual(completed["status"] as? String, "SUBTASK_COMPLETE")

        // Human activity must still stop before any model request.
        let humanBackend = FakeBackend(trees: [
            observation(token: "t0", children: [button("ax_1", "Save")], userActivity: "human"),
        ])
        let humanTransport = FakeTransport { request, _ in answer(request, "CLICK", target: "ax_1") }
        let stopped = await runner(humanBackend, humanTransport).run(target: target, subtask: try subtask(), dryRun: false)
        XCTAssertEqual(stopped["reason"] as? String, "user took control")
        XCTAssertTrue(humanTransport.requests.isEmpty)
    }

    func testLogLineIsRedactedJSONL() async throws {
        let backend = FakeBackend(trees: [observation(token: "t0", children: [field("ax_1", "Password")])])
        let transport = FakeTransport { request, index in
            index == 0 ? answer(request, "SET_VALUE", target: "ax_1", input: "input_0") : answer(request, "DONE")
        }
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("subtask-\(UUID().uuidString).jsonl").path
        let task = try subtask(["inputs": ["password": "hunter2"], "secret_inputs": ["password"]])
        _ = await runner(backend, transport).run(target: target, subtask: task, dryRun: false, logPath: path)
        let lines = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 2)
        let first = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
        XCTAssertEqual(first["choice"] as? String, "SET_VALUE")
        XCTAssertEqual(first["input_key"] as? String, "password")
        XCTAssertEqual(first["outcome"] as? String, "executed")
        XCTAssertFalse(lines.joined().contains("hunter2"))
    }

    func testInputKeyNamesNeverReachJevOrResult() async throws {
        let backend = FakeBackend(trees: [observation(token: "t0", children: [field("ax_1", "Password")])])
        let transport = FakeTransport { request, index in
            index == 0 ? answer(request, "SET_VALUE", target: "ax_1", input: "input_0") : answer(request, "DONE")
        }
        let task = try subtask(["inputs": ["hunter2": "hunter2"], "secret_inputs": ["hunter2"]])
        let result = await runner(backend, transport).run(target: target, subtask: task, dryRun: false)
        XCTAssertEqual(result["status"] as? String, "SUBTASK_COMPLETE")
        XCTAssertEqual(backend.mutations.first?.arguments["value"] as? String, "hunter2")
        XCTAssertFalse(transport.requestText.contains("hunter2"), "secret key name reached the model")
        let output = String(data: try JSONSerialization.data(withJSONObject: result), encoding: .utf8)!
        XCTAssertFalse(output.contains("hunter2"), "secret key name reached the result")
    }

    func testSecretLongerThanClipLimitIsRedactedBeforeTruncation() async throws {
        let secret = String(repeating: "s", count: 100) + String(repeating: "k", count: 101)
        let backend = FakeBackend(trees: [
            observation(token: "t0", children: [field("ax_1", "Password", value: secret), button("ax_2", secret)], ocr: secret),
        ])
        let transport = FakeTransport { request, _ in answer(request, "DONE") }
        let task = try subtask(["inputs": ["pw": secret], "secret_inputs": ["pw"]])
        _ = await runner(backend, transport).run(target: target, subtask: task, dryRun: false)
        XCTAssertFalse(transport.requests.isEmpty)
        XCTAssertFalse(transport.requestText.contains(String(repeating: "s", count: 20)), "clipped secret prefix leaked")
        XCTAssertFalse(transport.requestText.contains(String(repeating: "k", count: 20)), "clipped secret suffix leaked")
        XCTAssertTrue(transport.requestText.contains("[secret]"))
    }

    func testASecretStaysHiddenWhenTheScreenShowsOnlyPartsOfIt() async throws {
        // A long value is read without its middle, a page is taken apart at its line breaks, and its text has lost them.
        // The secret as it was given is in none of these.
        let letters = "abcdefghijklmnopqrstuvwxyz0123456789"
        let lines = (0..<9).map { "K\($0)\(letters.dropFirst($0 * 4))\(letters.prefix($0 * 4))" }
        for secret in [lines.joined(), lines.joined(separator: "\n"), "one line\n\(lines[0])"] {
            let read = ComputerUseNativeHostBackend.NativePlatform.abridged(secret), words = secret.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let extra: [String: Any] = ["inputs": ["key": secret], "secret_inputs": ["key"]]
            let window = FakeBackend(trees: [observation(token: "t0", children: [field("ax_1", "Key", value: read), button("ax_2", "Save"), text("ax_3", "Saved \(words)")])])
            let seen = FakeTransport { request, _ in answer(request, "DONE") }
            let one = await runner(window, seen).run(target: target, subtask: try subtask(extra), dryRun: false)
            let page = ScriptedPage({ [self] _ in [item("a.0", "textarea", "Key", ["value": read]), item("a.1", "button", "Save")] }, isStill: true)
            page.text = { _ in "[a.0] textbox \"Key\" = \"\(read)\"\nSaved \(words)" }
            let shown = FakeTransport { request, index in index == 0 ? answer(request, "CLICK", target: "a.1") : answer(request, "DONE") }
            let two = try await onPage(page, shown, extra)
            for text in [seen.requestText, "\(one)", shown.requestText, "\(two)"] {
                XCTAssertTrue(text.contains("[secret]"))
                let leaked = lines.flatMap { [String($0.prefix(20)), String($0.suffix(20))] }.filter { text.contains($0) }
                XCTAssertEqual(leaked, [])
            }
        }
    }

    func testRunnerObservationArgumentsAreAcceptedByRealBackendValidation() async throws {
        let seen = FakeBackend(trees: [observation(token: "t0", children: [button("ax_1", "Save")])])
        _ = await runner(seen, FakeTransport { request, _ in answer(request, "DONE") })
            .run(target: target, subtask: try subtask(), dryRun: false)
        let arguments = try XCTUnwrap(seen.calls.first { $0.name == "get_ui_tree" }?.arguments)
        XCTAssertEqual(arguments["ocr"] as? String, "auto")

        let window = ComputerUseNativeWindow(target: target, bounds: CGRect(x: 0, y: 0, width: 100, height: 100))
        let tree = #"{"id":"ax_0","role":"AXWindow","title":"Form","children":[{"id":"ax_1","role":"AXButton","title":"Save"}]}"#
        let real = ComputerUseNativeHostBackend(hooks: .init(
            listWindows: { _ in [window] }, userActivity: { _ in .none }, observedUserActivity: { _ in .none },
            activityMonitorAvailable: { true }, accessibilityPermission: { true }, axTargetAvailable: { _ in true },
            screenCapturePermission: { true }, capture: { _ in .unavailable("offline") }, uiTree: { _ in tree },
            settleWatcher: { _ in .immediate }))
        let result = await runner(real, FakeTransport { request, _ in answer(request, "DONE") })
            .run(target: target, subtask: try subtask(), dryRun: false)
        XCTAssertEqual(result["status"] as? String, "SUBTASK_COMPLETE", "\(result["reason"] ?? "")")
    }

    func testRiskyMenuRefusalFromBackendBecomesNeedsAgentAndRisksAreAlwaysSent() async throws {
        let backend = FakeBackend(trees: [observation(token: "t0", children: [button("ax_1", "Save")])])
        backend.mutationText = "native computer-use error: semantic_action_failed\nrisky menu item 'Close' requires allowed_risks close"
        backend.mutationError = true
        let transport = FakeTransport { request, _ in answer(request, "HOTKEY", hotkey: "MOD+S") }
        let result = await runner(backend, transport).run(target: target, subtask: try subtask(), dryRun: false)
        XCTAssertEqual(result["status"] as? String, "NEEDS_AGENT")
        XCTAssertTrue((result["reason"] as? String)?.contains("risk category") == true)
        XCTAssertEqual(backend.mutations.first?.arguments["allowed_risks"] as? [String], [])

        let allowed = FakeBackend(trees: [observation(token: "t0", children: [button("ax_1", "Save")])])
        _ = await runner(allowed, FakeTransport { request, index in
            index == 0 ? answer(request, "HOTKEY", hotkey: "MOD+S") : answer(request, "DONE")
        }).run(target: target, subtask: try subtask(["allowed_risks": ["send", "close"]]), dryRun: false)
        XCTAssertEqual(allowed.mutations.first?.arguments["allowed_risks"] as? [String], ["close", "send"])
    }

    func testMCPValidationErrorNeverEchoesSecret() async throws {
        let lock = FileManager.default.temporaryDirectory.appendingPathComponent("mac-use-tests-\(UUID().uuidString)/computer-use.lock")
        let backend = FakeBackend(trees: [observation(token: "t0", children: [button("ax_1", "Save")])])
        let handler = ManagedComputerUseMCP(
            queue: ComputerUseHostQueue(lockURL: lock), backend: backend,
            jevAvailable: { true }, jevTransport: FakeTransport { request, _ in answer(request, "DONE") })
        let (isError, message) = try await call(handler, [
            "target_pid": 42, "target_window_id": 7, "goal": "x", "verification": ["v"],
            "inputs": ["token": "hunter2"], "secret_inputs": ["token"], "allowed_risks": ["hunter2"],
        ])
        XCTAssertTrue(isError)
        XCTAssertTrue(message.contains("allowed_risks"), message)
        XCTAssertFalse(message.contains("hunter2"), message)
        let (_, other) = try await call(handler, [
            "target_pid": 42, "target_window_id": 7, "goal": "hunter2", "verification": "hunter2",
            "inputs": ["token": "hunter2"], "secret_inputs": ["token"],
        ])
        XCTAssertFalse(other.contains("hunter2"), other)
    }

    private func call(_ handler: ManagedComputerUseMCP, _ arguments: [String: Any]) async throws -> (Bool, String) {
        let message: [String: Any] = [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": "run_subtask", "arguments": arguments],
        ]
        let line = String(data: try JSONSerialization.data(withJSONObject: message), encoding: .utf8)!
        let raw = await handler.handle(line)
        let reply = try XCTUnwrap(raw)
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any])
        let result = try XCTUnwrap(envelope["result"] as? [String: Any])
        let parts = try XCTUnwrap(result["content"] as? [[String: Any]])
        return (result["isError"] as? Bool ?? false, parts.first?["text"] as? String ?? "")
    }

    func testMCPRunSubtaskReportsFieldErrorsAndMissingKey() async throws {
        let lock = FileManager.default.temporaryDirectory.appendingPathComponent("mac-use-tests-\(UUID().uuidString)/computer-use.lock")
        let backend = FakeBackend(trees: [observation(token: "t0", children: [button("ax_1", "Save")])])
        let keyed = ManagedComputerUseMCP(
            queue: ComputerUseHostQueue(lockURL: lock), backend: backend,
            jevAvailable: { true }, jevTransport: FakeTransport { request, _ in answer(request, "DONE") })
        let (invalid, message) = try await call(keyed, ["target_pid": 42, "target_window_id": 7, "goal": "x", "verification": "v"])
        XCTAssertTrue(invalid)
        XCTAssertTrue(message.contains("verification"), message)
        XCTAssertTrue(backend.calls.isEmpty)

        let (done, text) = try await call(keyed, [
            "target_pid": 42, "target_window_id": 7, "goal": "x", "verification": ["v"],
        ])
        XCTAssertFalse(done)
        XCTAssertTrue(text.contains("SUBTASK_COMPLETE"), text)

        let unkeyed = ManagedComputerUseMCP(
            queue: ComputerUseHostQueue(lockURL: lock), backend: backend, jevAvailable: { false })
        let (missing, note) = try await call(unkeyed, [
            "target_pid": 42, "target_window_id": 7, "goal": "x", "verification": ["v"],
        ])
        XCTAssertTrue(missing)
        XCTAssertTrue(note.contains("run_subtask needs OPENROUTER_API_KEY or a Jev key"), note)
    }

    func testEveryOptionIsAWholeStepAndNoChoiceHasASingleOne() async throws {
        // Asked apart, "set" came with a checkbox as the target and "a value is missing" with the list that
        // held it. And some decision models reject a choice of one option with HTTP 422.
        let box: [String: Any] = ["id": "ax_2", "role": "AXCheckBox", "title": "Accept", "value": "0"]
        let transport = FakeTransport { request, _ in answer(request, "BLOCKED") }
        _ = await runner(FakeBackend(trees: [observation(token: "t0", children: [field("ax_1", "Name"), box])]), transport)
            .run(target: target, subtask: try subtask(["inputs": ["name": "Ana"]]), dryRun: false)
        let questions = try XCTUnwrap(transport.requests.first?["questions"] as? [String: [String: Any]])
        let steps = try XCTUnwrap(questions["next"]?["criteria"] as? [String: String])
        XCTAssertEqual(Set(steps.keys.filter { $0.hasPrefix("ax_") }), ["ax_1=input_0", "ax_2"])
        for (name, question) in questions where question["type"] as? String == "choice" {
            XCTAssertGreaterThan((question["criteria"] as? [String: Any])?.count ?? 0, 1, name)
        }
    }

    func testHistoryNamesTheModelThatDecidedEachStep() async throws {
        let backend = FakeBackend(trees: [
            observation(token: "t0", children: [button("ax_1", "Save"), button("ax_2", "Cancel")]),
            observation(token: "t1", children: [button("ax_1", "Save"), button("ax_2", "Cancel")]),
        ])
        let transport = FakeTransport { request, index in
            var reply = index == 0 ? answer(request, "CLICK", target: "ax_1") : answer(request, "DONE")
            reply["engine"] = "liquid/d1.3-ultra"
            reply["fallback_reason"] = "nace-ai/drex-max-v2 HTTP 503"
            return reply
        }
        let result = await runner(backend, transport).run(target: target, subtask: try subtask(), dryRun: false)
        XCTAssertEqual(result["status"] as? String, "SUBTASK_COMPLETE")
        let history = try XCTUnwrap(result["history"] as? [[String: Any]])
        XCTAssertEqual(history.first?["engine"] as? String, "liquid/d1.3-ultra")
        XCTAssertEqual(history.first?["fallback_reason"] as? String, "nace-ai/drex-max-v2 HTTP 503")
    }

    func testRunnerStopsBeforeSecondStepWhenEscStopRequested() async throws {
        // Esc twice is the user's stop gesture; the loop must not observe or act again.
        let backend = FakeBackend(trees: [
            observation(token: "t0", children: [button("ax_1", "Save")]),
            observation(token: "t1", children: [button("ax_1", "Save")]),
        ])
        let transport = FakeTransport { request, index in
            index == 0 ? answer(request, "CLICK", target: "ax_1") : answer(request, "DONE")
        }
        // At the start, before the action, in its turn, and before the second step.
        let count = StopRequestSequence([0, 0, 0, 1])
        let result = await runner(backend, transport, stopRequestCount: { count.next() })
            .run(target: target, subtask: try subtask(), dryRun: false)
        XCTAssertEqual(result["status"] as? String, "NEEDS_AGENT")
        XCTAssertEqual(result["reason"] as? String, "stopped: the user pressed Esc twice")
        XCTAssertEqual(backend.mutations.count, 1)
        XCTAssertEqual(transport.requests.count, 1)
    }

    // MARK: Several steps per decision

    private func text(_ id: String, _ value: String) -> [String: Any] { ["id": id, "role": "AXStaticText", "value": value] }

    /// The controls pressed or filled, in order.
    private func acted(_ backend: FakeBackend) -> [String] { backend.mutations.compactMap { $0.arguments["element_id"] as? String } }

    func testStepsTheModelNamedAheadAreTakenWithoutAskingAgain() async throws {
        // A decision takes most of a step's time and answers several questions at once, so the steps that
        // follow the first are asked for together with it.
        let form = { (token: String, name: String, done: String) in
            self.observation(token: token, children: [self.field("ax_1", "Name", value: name), self.button("ax_2", "Accept"), self.button("ax_3", "Save"), self.text("ax_4", done)])
        }
        let backend = FakeBackend(trees: [form("t0", "", ""), form("t1", "Ana", ""), form("t2", "Ana", "accepted"), form("t3", "Ana", "saved")])
        let transport = FakeTransport { request, index in
            index == 0 ? answer(request, "SET_VALUE", target: "ax_1", input: "input_0", then: ["ax_2", "ax_3", "NONE"]) : answer(request, "DONE")
        }
        let result = await runner(backend, transport).run(target: target, subtask: try subtask(["inputs": ["name": "Ana"]]), dryRun: false)
        XCTAssertEqual(result["status"] as? String, "SUBTASK_COMPLETE", "\(result["reason"] ?? "")")
        XCTAssertEqual(acted(backend), ["ax_1", "ax_2", "ax_3"])
        XCTAssertEqual(transport.requests.count, 2)
        XCTAssertEqual(backend.mutations.map { $0.arguments["expected_state_token"] as? String }, ["t0", "t1", "t2"], "each step still acts on a fresh read")
        XCTAssertEqual((result["history"] as? [[String: Any]])?.map { $0["planned"] as? Bool ?? false }, [false, true, true])
    }

    func testAPlannedStepIsDroppedWhenTheScreenIsNotWhatItWasPlannedOn() async throws {
        // The plan was made before the first step. Anything unexpected after it means asking again, or a
        // press meant for one screen lands on another.
        let first = observation(token: "t0", children: [button("ax_1", "Next"), button("ax_2", "Agree")])
        let sheet: [String: Any] = ["id": "ax_9", "role": "AXSheet", "description": "alert"]
        // A table that scrolls gives its buttons to other rows.
        func rows(_ names: String...) -> [[String: Any]] {
            names.enumerated().map { ["id": "ax_7\($0)", "role": "AXRow", "children": [text("ax_6\($0)", $1), button("ax_\($0 + 1)", "Open")]] }
        }
        let cases: [(String, String, [String], Double)] = [
            ("no effect", first, ["ax_2"], 0.95),
            ("only the clock went on", observation(token: "t1", children: [button("ax_1", "Next"), button("ax_2", "Agree"), text("ax_3", "Offer ends in 0:09:59")]), ["ax_2"], 0.95),
            ("a dialog came up", observation(token: "t1", children: [button("ax_1", "Next"), button("ax_2", "Agree"), sheet]), ["ax_2"], 0.95),
            ("another label", observation(token: "t1", children: [button("ax_1", "Next"), button("ax_2", "Agree to all")]), ["ax_2"], 0.95),
            ("gone", observation(token: "t1", children: [button("ax_1", "Next")]), ["ax_2"], 0.95),
            ("another row under the same button", observation(token: "t1", children: rows("Bruno", "Ana")), ["ax_2"], 0.95),
            ("one dialog in place of another", observation(token: "t1", children: [button("ax_1", "Next"), button("ax_2", "Agree"), ["id": "ax_8", "role": "AXSheet", "description": "alert"]]), ["ax_2"], 0.95),
            ("not sure", observation(token: "t1", children: [button("ax_1", "Next"), button("ax_2", "Agree"), text("ax_3", "Page 2")]), ["ax_2"], 0.8),
            ("the same one twice", observation(token: "t1", children: [button("ax_1", "Next"), button("ax_2", "Agree"), text("ax_3", "Page 2")]), ["ax_1", "ax_2"], 0.95),
        ]
        for (name, after, then, confidence) in cases {
            let before = name.contains("row") ? observation(token: "t0", children: rows("Ana", "Bruno"))
                : name.contains("clock") ? observation(token: "t0", children: [button("ax_1", "Next"), button("ax_2", "Agree"), text("ax_3", "Offer ends in 0:10:00")])
                : name.contains("in place of") ? observation(token: "t0", children: [button("ax_1", "Next"), button("ax_2", "Agree"), sheet]) : first
            let backend = FakeBackend(trees: [before, after])
            let transport = FakeTransport { request, index in
                index == 0 ? answer(request, "CLICK", target: "ax_1", then: then, thenConfidence: confidence) : answer(request, "DONE")
            }
            _ = await runner(backend, transport).run(target: target, subtask: try subtask(), dryRun: false)
            XCTAssertEqual(acted(backend), ["ax_1"], name)
            XCTAssertEqual(transport.requests.count, 2, name)
        }
    }

    func testPlanningStaysInsideTheLimitsOfTheServiceAndOfTheConstraints() async throws {
        // More than 16 questions or 255 options is a 422 for the whole decision; and only the first
        // action is checked against the constraints.
        let many = FakeBackend(trees: [observation(token: "t0", children: (1...5).map { field("ax_\($0)", "Field \($0)") } + (6...245).map { button("ax_\($0)", "Item \($0)") })])
        let transport = FakeTransport { request, _ in answer(request, "DONE") }
        _ = await runner(many, transport).run(target: target, subtask: try subtask([
            "verification": (1...8).map { "Check \($0)" }, "inputs": Dictionary(uniqueKeysWithValues: (1...20).map { ("i\($0)", "v\($0)") })]), dryRun: false)
        let small = FakeBackend(trees: [observation(token: "t0", children: [button("ax_1", "Save"), button("ax_2", "Cancel")])])
        _ = await runner(small, transport).run(target: target, subtask: try subtask(["constraints": ["Do not save"]]), dryRun: false)
        _ = await runner(small, transport).run(target: target, subtask: try subtask(["verification": (1...8).map { "Check \($0)" }]), dryRun: false)
        // One question per field, each with every input there is.
        let inputs = Dictionary(uniqueKeysWithValues: (1...254).map { ("i\($0)", "v\($0)") })
        _ = await runner(FakeBackend(trees: [observation(token: "t0", children: (1...40).map { field("ax_\($0)", "Field \($0)") })]), transport).run(
            target: target, subtask: try subtask(["inputs": inputs, "shortcuts": Dictionary(uniqueKeysWithValues: (1...20).map { ("CTRL+F\($0)", "x") })]), dryRun: false)
        XCTAssertGreaterThan(transport.besides.count, 2)
        for request in transport.requests + transport.besides {
            let questions = try XCTUnwrap(request["questions"] as? [String: [String: Any]])
            XCTAssertLessThanOrEqual(questions.count, 16)
            for question in questions.values { XCTAssertLessThanOrEqual((question["criteria"] as? [String: Any])?.count ?? 0, 255) }
        }
        // Every question that there is, in one request: a sentence on a link, Enter that may send, an end not proven, a step without effect.
        let everything = FakeTransport { request, index in index == 2 ? answer(request, "DONE", verify: 0.1) : answer(request, "CLICK", target: index == 0 ? "a.3" : "a.0") }
        let page = ScriptedPage({ [self] _ in [item("a.0", "button", "Save"), item("a.1", "input", "Note", ["type": "text"]), item("a.2", "a", "Click here to send us all of your comments now"), item("a.3", "button", "Refresh")] }, isStill: true)
        _ = try await onPage(page, everything, ["verification": (1...8).map { "Check \($0)" }, "constraints": ["Stay here"], "inputs": ["note": "x"]])
        let most = try XCTUnwrap(everything.requests.map { ($0["questions"] as? [String: Any] ?? [:]).keys.sorted() }.max { $0.count < $1.count })
        XCTAssertTrue(["repeat", "once_0", "commands", "enter_sends", "constraint_ok"].allSatisfy(most.contains), "\(most)")
        XCTAssertLessThanOrEqual(most.count, 16, "\(most)")
        func plans(_ index: Int) -> Int { (transport.requests[index]["questions"] as? [String: Any] ?? [:]).keys.filter { $0.hasPrefix("then_") }.count }
        XCTAssertEqual(plans(1), 0)
        XCTAssertGreaterThan(plans(2), 0)
    }

    // MARK: Forms

    private func box(_ id: String, _ title: String, on: Bool = false) -> [String: Any] {
        ["id": id, "role": "AXCheckBox", "title": title, "value": on ? "1" : "0", "enabled": true]
    }

    /// Runs a form of three fields, a box and Save; `after` is what the screen shows once the first field is set.
    private func fill(_ needs: [String: Any]?, after: [[String: Any]]? = nil, submit: String = "NONE") async throws -> (acted: [String], decisions: Int, result: [String: Any]) {
        let form = [field("ax_1", "Name"), field("ax_2", "Email"), field("ax_3", "Phone"), box("ax_4", "Accept"), button("ax_5", "Save")]
        // Every read differs, as it does when each step had an effect.
        let backend = FakeBackend(trees: [observation(token: "t0", children: form)] + (1...9).map { observation(token: "t\($0)", children: (after ?? form) + [text("ax_9", "step \($0)")]) })
        let transport = FakeTransport(beside: { request in needs.map { MacUseTests.form(request, $0, last: "ax_5") } ?? ["error": "busy"] }) { request, index in
            index == 0 ? answer(request, "SET_VALUE", target: "ax_1", input: "input_0", submit: submit, then: needs == nil ? ["ax_5"] : []) : answer(request, "DONE")
        }
        let result = await runner(backend, transport).run(
            target: target, subtask: try subtask(["inputs": ["a": "Ana", "b": "ana@example.com"]]), dryRun: false)
        return (acted(backend), transport.requests.count, result)
    }

    func testAWholeFormTakesOneDecision() async throws {
        // Asked for step 4 or 5 of a form the model was guessing, so a form took one decision for every three
        // fields. What one field needs it knows, whatever the order.
        let filled = try await fill(["Name": "input_0", "Email": "input_1", "Accept": 0.98])
        XCTAssertEqual(filled.acted, ["ax_1", "ax_2", "ax_4", "ax_5"])
        XCTAssertEqual(filled.decisions, 2, "one for the form, one to see that it is done")
        XCTAssertEqual(filled.result["status"] as? String, "SUBTASK_COMPLETE")
    }

    func testAFormIsNotSentOffWhileAnythingAboutItIsOpen() async throws {
        // Saving a form with a field missing is worse than asking once more.
        for (name, needs, expected) in [
            ("one field unsure", ["Name": "input_0", "Email": "input_1", "Phone": ("KEEP", 0.6), "Accept": 0.98], ["ax_1", "ax_2", "ax_4"]),
            ("one needs what nobody gave", ["Name": "input_0", "Email": "input_1", "Phone": "OTHER"], ["ax_1", "ax_2"]),
            ("one box unsure", ["Name": "input_0", "Email": "input_1", "Accept": 0.5], ["ax_1", "ax_2"]),
            ("the first field answered otherwise", ["Name": "input_1", "Email": "input_1", "Accept": 0.98], ["ax_1", "ax_2", "ax_4"]),
            ("no answer about the fields", nil, ["ax_1"]),
        ] as [(String, [String: Any]?, [String])] {
            let result = try await fill(needs)
            XCTAssertEqual(result.acted, expected, name)
        }
        // Choosing a country brought up a field for the state.
        let grown = try await fill(["Name": "input_0", "Email": "input_1"], after: [field("ax_1", "Name", value: "Ana"), field("ax_2", "Email"), field("ax_3", "Phone"), box("ax_4", "Accept"), field("ax_6", "State"), button("ax_5", "Save")])
        XCTAssertEqual(grown.acted, ["ax_1", "ax_2"])
        // Enter already sends it.
        let entered = try await fill(["Name": "input_0", "Email": "input_1"], submit: "ENTER")
        XCTAssertEqual(entered.acted, ["ax_1"])
    }

    func testARadioButtonThatIsOnAndAFieldThatIsRightAreLeftAlone() async throws {
        let radio = { (id: String, title: String, on: String) -> [String: Any] in ["id": id, "role": "AXRadioButton", "title": title, "value": on] }
        let backend = FakeBackend(trees: [observation(token: "t0", children: [field("ax_1", "Name"), field("ax_2", "City", value: "Rio"), radio("ax_3", "Post", "1"), radio("ax_4", "Courier", "0"), button("ax_5", "Save")]),
                                          observation(token: "t1", children: [field("ax_1", "Name", value: "Ana"), field("ax_2", "City", value: "Rio"), radio("ax_3", "Post", "1"), radio("ax_4", "Courier", "0"), button("ax_5", "Save")])])
        let transport = FakeTransport(beside: { form($0, ["City": "input_1", "Post": 0.99, "Courier": 0.98]) }) { request, index in
            index == 0 ? answer(request, "SET_VALUE", target: "ax_1", input: "input_0") : answer(request, "DONE")
        }
        _ = await runner(backend, transport).run(target: target, subtask: try subtask(["inputs": ["a": "Ana", "b": "Rio"]]), dryRun: false)
        XCTAssertEqual(acted(backend), ["ax_1", "ax_4"], "only another radio button turns one off, and Rio is there already")
    }

    func testAListPressedOpenIsChosenFromBeforeTheRestOfTheForm() async throws {
        // Its menu was open, and the box behind it did not take the press that was planned next.
        let list: [String: Any] = ["id": "ax_2", "role": "AXPopUpButton", "title": "Country", "value": "Brazil"]
        let form = [field("ax_1", "Name", value: "Ana"), list, box("ax_4", "Accept"), button("ax_5", "Save")]
        let backend = FakeBackend(trees: [observation(token: "t0", children: form), observation(token: "t1", children: form + [["id": "ax_6", "role": "AXMenuItem", "title": "Chile"]])])
        let transport = FakeTransport(beside: { MacUseTests.form($0, ["Accept": 0.98], last: "ax_5") }) { request, index in
            index == 0 ? answer(request, "CLICK", target: "ax_2") : answer(request, "DONE")
        }
        _ = await runner(backend, transport).run(target: target, subtask: try subtask(["inputs": ["a": "Ana"]]), dryRun: false)
        XCTAssertEqual(acted(backend), ["ax_2"])
    }

    func testAnOptionOfALongListIsAQuestionOfItsOwn() async throws {
        // 138 countries as 138 more steps to choose from, four times over, is slow and leaves no room for the rest.
        let countries = (1...138).map { "Country \($0)" }
        let list: [String: Any] = ["id": "ax_1", "role": "AXPopUpButton", "title": "Country", "value": "Country 1", "children": countries.map { ["role": "AXMenuItem", "title": $0] }]
        func run(_ choice: String) async throws -> (backend: FakeBackend, transport: FakeTransport, result: [String: Any]) {
            let backend = FakeBackend(trees: [observation(token: "t0", children: [list, button("ax_2", "Save")]), observation(token: "t1", children: [list, button("ax_2", "Save"), text("ax_3", "Saved")])])
            let transport = FakeTransport(beside: { request in
                let options = (request["questions"] as? [String: [String: Any]])?["need_0"]?["criteria"] as? [String: String] ?? [:]
                return form(request, ["Country": options.first { $0.value.contains("\"\(choice)\"") }?.key ?? "OTHER"])
            }) { request, index in index == 0 ? answer(request, "SET_VALUE", target: "ax_1", input: "choose") : answer(request, "DONE") }
            let result = await runner(backend, transport).run(target: target, subtask: try subtask(), dryRun: false)
            return (backend, transport, result)
        }
        let chosen = try await run("Country 87")
        XCTAssertEqual(chosen.backend.mutations.first?.arguments["value"] as? String, "Country 87")
        let options = try XCTUnwrap((chosen.transport.requests.first?["questions"] as? [String: [String: Any]])?["next"]?["criteria"] as? [String: String])
        XCTAssertLessThan(options.count, 20)
        let missing = try await run("Atlantis")
        XCTAssertEqual(missing.result["status"] as? String, "NEEDS_INPUT")
        XCTAssertEqual(((missing.result["needs_input"] as? [String: Any])?["options"] as? [String])?.count, 138, "the caller sees what there is to choose from")
        XCTAssertTrue(missing.backend.mutations.isEmpty)
    }

    func testWhatWasTypedIsSaidSoTheRestIsClear() async throws {
        // "Paulista" alone could be a street or a district; as the one input left it can only be the street.
        let backend = FakeBackend(trees: [observation(token: "t0", children: [field("ax_1", "Name")]), observation(token: "t1", children: [field("ax_1", "Name", value: "Ana")])])
        let transport = FakeTransport { request, index in index == 0 ? answer(request, "SET_VALUE", target: "ax_1", input: "input_0") : answer(request, "DONE") }
        _ = await runner(backend, transport).run(target: target, subtask: try subtask(["inputs": ["a": "Ana", "b": "Paulista"]]), dryRun: false)
        let inputs = (transport.requests.last?["state"] as? [String: Any]).flatMap { ($0["subtask"] as? [String: Any])?["inputs"] as? [String: String] }
        XCTAssertEqual(inputs, ["input_0": "a: Ana (already typed)", "input_1": "b: Paulista"])
    }

    func testTheNameTheCallerGaveAValueReachesTheModelUnlessItIsTheSecret() async throws {
        // Nine values for nine fields without their names: "Bela Vista" was not sure to be the district, and stayed out.
        let backend = FakeBackend(trees: [observation(token: "t0", children: [field("ax_1", "District"), field("ax_2", "Code")])])
        let transport = FakeTransport { request, _ in answer(request, "BLOCKED") }
        _ = await runner(backend, transport).run(target: target, subtask: try subtask(["inputs": ["district": "Bela Vista", "code": "hunter2", "hunter3": "hunter3"], "secret_inputs": ["code", "hunter3"]]), dryRun: false)
        let options = try offered(transport)
        XCTAssertEqual(options["ax_1=input_1"], "Set AXTextField \"District\" to input_1: district: Bela Vista")
        XCTAssertEqual(options["ax_2=input_0"], "Set AXTextField \"Code\" to input_0: code: [secret]", "with two secrets it could not tell which goes where")
        XCTAssertFalse(transport.requestText.contains("hunter"))
        let quoted = FakeTransport { request, _ in answer(request, "BLOCKED") }
        _ = await runner(backend, quoted).run(target: target, subtask: try Subtask.parse(["goal": #"Set the district to "Bela Vista""#]), dryRun: false)
        XCTAssertEqual(try offered(quoted)["ax_1=input_0"], "Set AXTextField \"District\" to input_0: Bela Vista")
    }

    func testAFormIsNotSentOffWhileAFieldStillNeedsAValueThatWasSupplied() async throws {
        // Asked again after one field had been unsure, the model pressed Register with the district empty and called it complete.
        let form = { (district: String, note: String) in [self.field("ax_1", "Name", value: "Ana"), self.field("ax_2", "District", value: district), self.button("ax_3", "Register"), self.button("ax_4", "Help"), self.text("ax_9", note)] }
        func run(needs: [String: Any], last: String = "ax_3", press: String = "ax_3") async throws -> [String] {
            let backend = FakeBackend(trees: [observation(token: "t0", children: form("", "0")), observation(token: "t1", children: form("Bela Vista", "1")), observation(token: "t2", children: form("Bela Vista", "2"))])
            let transport = FakeTransport(beside: { MacUseTests.form($0, needs, last: last) }) { request, index in index < 1 ? answer(request, "CLICK", target: press) : answer(request, "DONE") }
            _ = await runner(backend, transport).run(target: target, subtask: try subtask(["inputs": ["district": "Bela Vista"]]), dryRun: false)
            return acted(backend)
        }
        let held = try await run(needs: ["District": ("input_0", 0.7)])
        XCTAssertEqual(held.first, "ax_2")
        let guess = try await run(needs: ["District": ("input_0", 0.4)])
        XCTAssertEqual(guess.first, "ax_3", "a guess about the field is no reason to hold the button back")
        let other = try await run(needs: ["District": ("input_0", 0.7)], press: "ax_4")
        XCTAssertEqual(other.first, "ax_4", "any other button may be what opens the way to the field")
    }

    func testACompleteRunNamesTheInputsThatWereNeverTyped() async throws {
        let done = observation(token: "t0", children: [field("ax_1", "Name", value: "Ana"), button("ax_2", "Save")])
        func run(_ extra: [String: Any]) async throws -> [String: Any] {
            await runner(FakeBackend(trees: [done]), FakeTransport { request, _ in answer(request, "DONE") }).run(target: target, subtask: try subtask(extra), dryRun: false)
        }
        let missing = try await run(["inputs": ["name": "Ana", "district": "Bela Vista"]])
        XCTAssertEqual(missing["status"] as? String, "SUBTASK_COMPLETE")
        XCTAssertEqual(missing["inputs_not_typed"] as? [String], ["district"], "the name is in its field already")
        // An end that is not proven may be so for exactly that.
        let unproven = await runner(FakeBackend(trees: [done]), FakeTransport { request, index in index == 0 ? answer(request, "DONE", verify: 0.1) : answer(request, "BLOCKED") })
            .run(target: target, subtask: try subtask(["inputs": ["name": "Ana", "district": "Bela Vista"]]), dryRun: false)
        XCTAssertEqual(unproven["status"] as? String, "NEEDS_AGENT")
        XCTAssertEqual(unproven["inputs_not_typed"] as? [String], ["district"])
        XCTAssertTrue((missing["reason"] as? String)?.hasSuffix("district") == true, "\(missing["reason"] ?? "")")
        let quoted = try await run(["goal": #"Press "Save""#])
        XCTAssertNil(quoted["inputs_not_typed"], "a quoted text can be the label of a button")
    }

    private func list(_ ref: String, _ name: String, _ options: [String], value: String = "Choose") -> [String: Any] {
        item(ref, "select", name, ["value": value, "options": (["Choose"] + options).map { ["text": $0] }])
    }

    private typealias Steps = [(target: String, text: String?)]

    /// Takes these steps on a form, a press or a text to set each, and leaves it with the last one. `used` is what the
    /// model answers about every input it is asked for.
    private func leave(
        _ form: [[String: Any]], _ inputs: [String: Any], _ steps: Steps, used: Double? = nil, secret: [String] = []
    ) async throws -> (result: [String: Any], left: [String]?, asked: [[String: Any]], sent: String) {
        let page = ScriptedPage { [self] count in count < steps.count ? form : [item("a.90", "a", "Back"), item("a.91", "a", "Home")] }
        let transport = FakeTransport(beside: { request in
            let questions = (request["questions"] as? [String: Any] ?? [:]).filter { $0.key.hasPrefix("used_") }
            return ["answers": used.map { used in questions.mapValues { _ in ["noul": used] } } ?? [:]]
        }) { request, index in
            guard index < steps.count else { return answer(request, "DONE") }
            guard let text = steps[index].text else { return answer(request, "CLICK", target: steps[index].target) }
            let options = (request["questions"] as? [String: [String: Any]])?["next"]?["criteria"] as? [String: String] ?? [:]
            let source = options.first { $0.key.hasPrefix(steps[index].target + "=") && ($0.value.contains("\"\(text)\"") || $0.value.contains(": \(text)")) }?.key.components(separatedBy: "=").last
            return answer(request, "SET_VALUE", target: steps[index].target, input: source ?? "missing")
        }
        let result = try await onPage(page, transport, ["inputs": inputs, "secret_inputs": secret])
        XCTAssertEqual(result["status"] as? String, "SUBTASK_COMPLETE", "\(result["reason"] ?? "") \(steps)")
        XCTAssertEqual(result["actions_taken"] as? Int, steps.count, "\(steps)")
        return (result, result["inputs_not_typed"] as? [String], transport.besides.filter { ($0["questions"] as? [String: Any])?["used_0"] != nil }, transport.requestText)
    }

    func testAnInputThatWasUsedIsNotReportedAsLeftOver() async throws {
        // A list is offered only its own options, so "Brazil" was chosen without a word that it is the country. Save left
        // the form, nothing showed it any more, and the caller was told that the country had never been typed.
        let name = item("a.0", "input", "Name", ["type": "text"]), save = item("a.9", "button", "Save")
        let chosen = try await leave([name, list("a.1", "Country", ["Brazil", "Chile"]), save], ["name": "Ana", "country": "Brazil"], [("a.0", "Ana"), ("a.1", "Brazil"), ("a.9", nil)])
        XCTAssertEqual(chosen.result["reason"] as? String, "all verification criteria met")
        XCTAssertEqual((chosen.result["history"] as? [[String: Any]])?[1]["option"] as? String, "Brazil", "the page is gone, so only this says what was chosen")
        let written = try await leave([list("a.1", "Cidade / UF", ["São Paulo", "Curitiba"]), save], ["cidade": "SAO PAULO"], [("a.1", "São Paulo"), ("a.9", nil)])
        let there = try await leave([item("a.0", "input", "Full name", ["type": "text", "value": "Ana"]), save], ["name": "Ana"], [("a.9", nil)])
        for run in [chosen, written, there] {
            XCTAssertNil(run.left)
            XCTAssertTrue(run.asked.isEmpty, "its text in the field of that name is proof enough")
        }
    }

    func testWhetherAnInputWasUsedInAnotherWayIsForTheModelToSay() async throws {
        // Of the inputs that no field took as they are most were used all the same, and some were really left out.
        let save = item("a.9", "button", "Save")
        let cases: [(why: String, form: [[String: Any]], inputs: [String: Any], steps: Steps)] = [
            ("a code for what the list calls by its name", [list("a.1", "Country", ["Brazil", "Chile"]), save], ["country": "BR"], [("a.1", "Brazil"), ("a.9", nil)]),
            ("a number in words", [list("a.1", "Table for", ["1 guest", "4 guests"]), save], ["guests": 4], [("a.1", "4 guests"), ("a.9", nil)]),
            ("a list drawn by the page itself", [item("a.1", "combobox", "Country", ["value": "Choose"]), item("a.2", "option", "Brazil"), save], ["country": "Brazil"], [("a.2", nil), ("a.9", nil)]),
            ("one of several buttons to choose from", [item("a.1", "input", "Pro", ["type": "radio", "on": false]), save], ["plan": "pro"], [("a.1", nil), ("a.9", nil)]),
            ("the row in which to press", [item("a.1", "button", "Edit", ["place": "Invoice 1044 Delta Corp"]), save], ["invoice": 1044], [("a.1", nil), ("a.9", nil)]),
            ("a yes that a box answers", [item("a.1", "input", "I have read it", ["type": "checkbox", "on": false]), save], ["terms": true], [("a.1", nil), ("a.9", nil)]),
            ("a list of another name", [list("a.1", "Nation", ["Brazil"]), save], ["country": "Brazil"], [("a.1", "Brazil"), ("a.9", nil)]),
            ("a number that another field shows", [item("a.1", "input", "Rooms", ["type": "text", "value": "4"]), save], ["floor": 4], [("a.9", nil)]),
            ("one list and two inputs of its value", [list("a.1", "Billing", ["Brazil"]), save], ["billing": "Brazil", "shipping": "Brazil"], [("a.1", "Brazil"), ("a.9", nil)]),
        ]
        for (why, form, inputs, steps) in cases {
            let used = try await leave(form, inputs, steps, used: 0.9)
            XCTAssertNil(used.left, why)
            XCTAssertEqual(used.asked.count, 1, why)
            let unused = try await leave(form, inputs, steps, used: 0.1)
            XCTAssertEqual(unused.left, inputs.keys.sorted(), why)
            XCTAssertTrue((unused.result["reason"] as? String)?.hasSuffix(inputs.keys.sorted().joined(separator: ", ")) == true, "\(unused.result["reason"] ?? "")")
        }
    }

    func testTheModelJudgesInputsByTheStepsAndByTheFormAsItWasLastSeen() async throws {
        let form = [list("a.1", "Country", ["Brazil"]), item("a.2", "input", "District", ["type": "text"]), item("a.3", "input", "News", ["type": "checkbox", "on": true]),
                    item("a.4", "input", "Code", ["type": "text"]), item("a.9", "button", "Save", ["place": "New client"])]
        let run = try await leave(form, ["country": "BR", "district": "Bela Vista", "code": "hunter2", "pin": "hunter3"],
                                  [("a.1", "Brazil"), ("a.4", "code"), ("a.9", nil)], used: 0.1, secret: ["code", "pin"])
        let state = try XCTUnwrap(run.asked.first?["state"] as? [String: Any])
        XCTAssertEqual(state["steps"] as? NSArray, [
            ["action": "SET_VALUE", "target_name": "Country", "option": "Brazil"], ["action": "SET_VALUE", "target_name": "Code", "input_key": "code"],
            ["action": "CLICK", "target_name": "Save", "in": "New client"],
        ] as NSArray)
        XCTAssertEqual(state["fields"] as? [String], [#"Country = "Choose""#, #"District = """#, "News: on", #"Code = """#])
        let questions = (run.asked.first?["questions"] as? [String: [String: Any]] ?? [:]).compactMap { $0.value["instructions"] as? String }.sorted()
        XCTAssertEqual(questions.count, 2, "a secret is not asked about: without its value there is nothing to compare")
        XCTAssertTrue(questions[0].contains("country: BR") && questions[1].contains("district: Bela Vista"), "\(questions)")
        XCTAssertEqual(run.left, ["country", "district", "pin"])
        XCTAssertFalse(run.sent.contains("hunter"))
    }

    func testWithoutAnAnswerOnlyATellingTextCountsAsUsed() async throws {
        // The goal is reached, whether or not the service answers this last question.
        let save = item("a.9", "button", "Save")
        let nation = try await leave([list("a.1", "Nation", ["Brazil"]), save], ["country": "Brazil", "note": ""], [("a.1", "Brazil"), ("a.9", nil)])
        XCTAssertNil(nation.left, "and nothing could be typed of an empty value")
        let people = try await leave([list("a.1", "People", ["4"]), save], ["floor": 4], [("a.1", "4"), ("a.9", nil)])
        XCTAssertEqual(people.left, ["floor"], "a 4 can be anything")
        let both = try await leave([list("a.1", "Billing", ["Brazil"]), save], ["billing": "Brazil", "shipping": "Brazil"], [("a.1", "Brazil"), ("a.9", nil)])
        XCTAssertEqual(both.left, ["billing", "shipping"], "which of the two it was is not known")
    }

    func testAFormIsNotSentOffWhileAListStillNeedsAValueThatWasSupplied() async throws {
        // Only typed inputs held the button back. Of two inputs with one value the first list must not count for the second.
        let page = ScriptedPage { [self] count in
            count == 3 ? [item("a.90", "a", "Back"), item("a.91", "a", "Home")]
                : [list("a.1", "Bill to", ["Brazil", "Chile"], value: count > 0 ? "Brazil" : "Choose"), list("a.2", "Ship to", ["Brazil", "Chile"], value: count > 1 ? "Brazil" : "Choose"),
                   item("a.9", "button", "Register"), item("a.8", "button", "Help")]
        }
        let transport = FakeTransport(beside: { request in
            let questions = request["questions"] as? [String: [String: Any]] ?? [:]
            func brazil(_ name: String) -> (String, Double) { ((questions[name]?["criteria"] as? [String: String] ?? [:]).first { $0.value.contains("\"Brazil\"") }?.key ?? "OTHER", 0.7) }
            return form(request, ["Bill to": brazil("need_0"), "Ship to": brazil("need_1")], last: "a.9")
        }) { request, index in index < 3 ? answer(request, "CLICK", target: "a.9") : answer(request, "DONE") }
        let result = try await onPage(page, transport, ["inputs": ["billing": "Brazil", "shipping": "Brazil"]])
        XCTAssertEqual(page.pressed, ["a.1", "a.2", "a.9"], "\(result["reason"] ?? "")")
    }

    func testAListWithNothingButRiskyOptionsTakesNoInputEither() async throws {
        // Its options were withheld, and so it was offered the inputs like a text field; the page knows "Delete" as "del" too.
        let page = ScriptedPage { [self] _ in [item("a.1", "select", "With the selected", ["value": "", "options": [["text": "Delete"], ["text": "Send"]]]), item("a.2", "input", "Note", ["type": "text"])] }
        let transport = FakeTransport { request, _ in answer(request, "BLOCKED") }
        let result = try await onPage(page, transport, ["inputs": ["action": "del"]])
        XCTAssertEqual(Set(try offered(transport).keys.filter { $0.hasPrefix("a.") }), ["a.2=input_0"])
        XCTAssertTrue((result["reason"] as? String)?.contains("withheld for risk: delete, send") == true, "\(result["reason"] ?? "")")
    }

    // MARK: Long pages

    func testALongPageIsNarrowedToWhatTheGoalMayNeed() async throws {
        // Only the first 200 controls used to be offered, so a link at the foot of a page did not exist.
        let links = (1...600).map { ["id": "ax_\($0)", "role": "AXLink", "title": "Item \($0)"] as [String: Any] }
        let page = [field("ax_900", "Search")] + links + [["id": "ax_700", "role": "AXLink", "title": "Careers"], text("ax_701", "All rights reserved")]
        let backend = FakeBackend(trees: [observation(token: "t0", children: page), observation(token: "t1", children: [text("ax_1", "Open positions")])])
        let transport = FakeTransport(beside: { request in
            let questions = request["questions"] as? [String: [String: Any]] ?? [:]
            return ["answers": questions.mapValues { question -> [String: Any] in
                let options = question["criteria"] as? [String: String] ?? [:]
                XCTAssertLessThanOrEqual(options.count, 255)
                return ["choice": "NONE", "confidence": 0.9, "probabilities": options.mapValues { $0.contains("Careers") ? 0.5 : 0.001 }]
            }]
        }) { request, index in index == 0 ? answer(request, "CLICK", target: "ax_700") : answer(request, "DONE") }
        let result = await runner(backend, transport).run(target: target, subtask: try subtask(["inputs": ["term": "sofa"]]), dryRun: false)
        XCTAssertEqual(result["status"] as? String, "SUBTASK_COMPLETE", "\(result["reason"] ?? "")")
        XCTAssertEqual(acted(backend), ["ax_700"])
        let questions = try XCTUnwrap(transport.requests.first?["questions"] as? [String: [String: Any]])
        let options = try XCTUnwrap(questions["next"]?["criteria"] as? [String: String])
        XCTAssertLessThan(options.count, 60)
        XCTAssertNotNil(options["ax_900=input_0"], "a field stays, however many controls there are")
        XCTAssertNil(questions["then_2"], "asked about steps ahead on a long page, the model missed the next one")

        // Without an answer the first ones on the screen are offered, as before.
        let silent = FakeTransport(beside: { _ in ["error": "busy"] }) { request, _ in answer(request, "BLOCKED") }
        _ = await runner(FakeBackend(trees: [observation(token: "t0", children: page)]), silent).run(target: target, subtask: try subtask(), dryRun: false)
        let first = try XCTUnwrap((silent.requests.first?["questions"] as? [String: [String: Any]])?["next"]?["criteria"] as? [String: String])
        XCTAssertNotNil(first["ax_1"])
        XCTAssertNil(first["ax_700"])
    }

    func testALongPageIsShownAroundWhatMattersAndToItsEnd() async throws {
        // The card in question stood in the part that was left out, and so did what the page said last.
        let cards = (1...400).flatMap { number -> [[String: Any]] in
            [text("ax_\(number)1", "Card \(number) " + String(repeating: "x", count: 120)), ["id": "ax_\(number)2", "role": "AXButton", "title": "Follow \(number)"]]
        }
        let backend = FakeBackend(trees: [observation(token: "t0", children: cards + [text("ax_9", "Now following 228")])])
        let transport = FakeTransport(beside: { request in
            ["answers": (request["questions"] as? [String: [String: Any]] ?? [:]).mapValues { question -> [String: Any] in
                let options = question["criteria"] as? [String: String] ?? [:]
                return ["choice": "NONE", "confidence": 0.9, "probabilities": Dictionary(uniqueKeysWithValues: options.map { id, label in
                    (id, label.contains("Follow 228\"") ? 0.5 : 0.001 / (Double(id.dropFirst(3)) ?? 1))
                })]
            }]
        }) { request, _ in answer(request, "DONE") }
        _ = await runner(backend, transport).run(target: target, subtask: try subtask(), dryRun: false)
        let screen = try XCTUnwrap((transport.requests.first?["state"] as? [String: Any])?["screen"] as? String)
        XCTAssertLessThan(screen.count, 12_200)
        for part in ["Card 1 ", "Card 228 ", "Follow 228", "Now following 228", " more rows\n"] { XCTAssertTrue(screen.contains(part), part) }
        XCTAssertFalse(screen.contains("Card 300 "))
    }

    func testEqualControlsAreToldApartByTheRowThatHoldsThem() async throws {
        // A box stands before its text: named by the text before it, the box of Bruno was "at Ana".
        func row(_ number: Int, _ name: String) -> [String: Any] {
            ["id": "ax_\(number)0", "role": "AXRow", "children": [box("ax_\(number)1", ""), text("ax_\(number)2", name), button("ax_\(number)3", "Excluir")]]
        }
        let backend = FakeBackend(trees: [observation(token: "t0", children: [text("ax_1", "Inbox"), row(2, "Ana"), row(3, "Bruno")])])
        let transport = FakeTransport { request, _ in answer(request, "BLOCKED") }
        _ = await runner(backend, transport).run(target: target, subtask: try subtask(), dryRun: false)
        let options = try XCTUnwrap((transport.requests.first?["questions"] as? [String: [String: Any]])?["next"]?["criteria"] as? [String: String])
        XCTAssertEqual(options["ax_31"], "Press AXCheckBox \"\" in \"Bruno \"")
        XCTAssertFalse(transport.requestText.contains("Excluir"), "a withheld button is not named by its neighbours either")
    }

    func testAPlannedStepTheScreenRefusesIsAskedForAgain() async throws {
        // A list of suggestions came up over the next field. The first plan no longer fits, the goal still does.
        final class Covering: ComputerUseToolBackend, @unchecked Sendable {
            let inner: FakeBackend
            init(_ inner: FakeBackend) { self.inner = inner }
            func invoke(name: String, arguments: [String: Any]) async -> ComputerUseToolResult {
                let result = await inner.invoke(name: name, arguments: arguments)
                return arguments["element_id"] as? String == "ax_2" ? ComputerUseToolResult(text: "element is covered by listbox \"Suggestions\"", isError: true) : result
            }
        }
        let form = [field("ax_1", "City"), field("ax_2", "Street"), button("ax_3", "Curitiba")]
        let backend = FakeBackend(trees: [observation(token: "t0", children: form)] + (1...5).map { observation(token: "t\($0)", children: form + [text("ax_9", "\($0)")]) })
        let transport = FakeTransport(beside: { MacUseTests.form($0, ["Street": "input_1"]) }) { request, index in
            index == 0 ? answer(request, "SET_VALUE", target: "ax_1", input: "input_0") : index == 1 ? answer(request, "CLICK", target: "ax_3") : answer(request, "DONE")
        }
        let result = await runner(Covering(backend), transport).run(target: target, subtask: try subtask(["inputs": ["a": "Curitiba", "b": "XV"]]), dryRun: false)
        XCTAssertEqual(result["status"] as? String, "SUBTASK_COMPLETE", "\(result["reason"] ?? "")")
        XCTAssertEqual(acted(backend), ["ax_1", "ax_2", "ax_3"])
        XCTAssertEqual(result["actions_taken"] as? Int, 2)
    }

    // MARK: What the model is shown

    func testTheScreenIsShownInReadingOrderWithItsTextAndWithoutWithheldControls() async throws {
        // From the labels alone it never noticed that it was done: "46" and "Saved" are text, not buttons.
        // Six equal "Download" buttons are told apart by the row they stand in.
        let withheld: [String: Any] = ["id": "ax_5", "role": "AXButton", "title": "Excluir", "children": [text("ax_6", "Excluir")]]
        let backend = FakeBackend(trees: [observation(token: "t0", children: [
            text("ax_1", "Invoice 1"), button("ax_2", "Download"), text("ax_3", "Invoice 2"), button("ax_4", "Download"), withheld, text("ax_7", "2 invoices")])])
        let transport = FakeTransport { request, _ in answer(request, "BLOCKED") }
        let result = await runner(backend, transport).run(target: target, subtask: try subtask(), dryRun: false)
        let state = try XCTUnwrap(transport.requests.first?["state"] as? [String: Any])
        XCTAssertEqual(state["screen"] as? String, "Invoice 1\n[ax_2] AXButton \"Download\"\nInvoice 2\n[ax_4] AXButton \"Download\"\n2 invoices")
        XCTAssertFalse(transport.requestText.contains("Excluir"))
        XCTAssertTrue((state["withheld"] as? String)?.contains("delete") == true, "or it looks for another way to a goal only that control reaches")
        XCTAssertTrue((result["reason"] as? String)?.contains("allowed_risks") == true, "the caller learns what would let it go on")
        let options = try XCTUnwrap((transport.requests.first?["questions"] as? [String: [String: Any]])?["next"]?["criteria"] as? [String: String])
        XCTAssertEqual(options["ax_4"], "Press AXButton \"Download\" at \"Invoice 2\"")
        // The caller goes on from what it is given instead of reading the window again.
        XCTAssertEqual(result["state_token"] as? String, "t0")
        XCTAssertTrue((result["screen"] as? String)?.contains("[ax_4] AXButton \"Download\"") == true)
    }

    func testAPictureIsOnlyAddedWhenTheTextLeftTheModelStuckAndNothingSecretIsOnIt() async throws {
        final class Shots: @unchecked Sendable { private let lock = NSLock(); private var n = 0; func take() { lock.withLock { n += 1 } }; var count: Int { lock.withLock { n } } }
        func run(_ children: [[String: Any]], _ extra: [String: Any] = [:], _ script: @escaping @Sendable ([String: Any], Int) -> [String: Any]) async throws -> (status: String?, requests: [[String: Any]], shots: Int) {
            let shots = Shots(), transport = FakeTransport(script)
            let lock = FileManager.default.temporaryDirectory.appendingPathComponent("mac-use-tests-\(UUID().uuidString)/computer-use.lock")
            let result = await SubtaskRunner(backend: FakeBackend(trees: [observation(token: "t0", children: children)]), transport: transport, queue: ComputerUseHostQueue(lockURL: lock),
                                             sleep: { _ in }, stopRequestCount: { 0 }, image: { shots.take(); return ("data:image/png;base64,QUJD", nil) })
                .run(target: target, subtask: try subtask(extra), dryRun: false)
            return (result["status"] as? String, transport.requests, shots.count)
        }
        let sure = try await run([button("ax_1", "Save")]) { request, _ in answer(request, "DONE") }
        XCTAssertEqual(sure.shots, 0, "a picture costs a second")
        let stuck = try await run([button("ax_1", "Save")]) { request, index in answer(request, index == 0 ? "BLOCKED" : "DONE") }
        XCTAssertEqual(stuck.status, "SUBTASK_COMPLETE")
        XCTAssertTrue(stuck.requests.last?["state"] is [Any], "the second question carries the image")
        let password: [String: Any] = ["id": "ax_2", "role": "AXTextField", "subrole": "AXSecureTextField", "title": "Password"]
        let secure = try await run([button("ax_1", "Save"), password]) { request, _ in answer(request, "BLOCKED") }
        XCTAssertEqual(secure.shots, 0)
        let secret = try await run([field("ax_1", "Code")], ["inputs": ["code": "hunter2"], "secret_inputs": ["code"]]) { request, _ in answer(request, "BLOCKED") }
        XCTAssertEqual(secret.shots, 0, "a secret already typed would be on it")
    }

    // MARK: Being wrong

    func testDoneThatTheScreenDoesNotShowLooksForTheForgottenStep() async throws {
        // It filled a form, called it done and never pressed Save.
        let backend = FakeBackend(trees: [observation(token: "t0", children: [button("ax_1", "Save"), button("ax_2", "Cancel")]),
                                          observation(token: "t1", children: [button("ax_1", "Save"), button("ax_2", "Cancel"), text("ax_3", "Saved")])])
        let transport = FakeTransport { request, index in
            index == 0 ? answer(request, "DONE", verify: 0.1) : index == 1 ? answer(request, "CLICK", target: "ax_1") : answer(request, "DONE")
        }
        let result = await runner(backend, transport).run(target: target, subtask: try subtask(), dryRun: false)
        XCTAssertEqual(result["status"] as? String, "SUBTASK_COMPLETE", "\(result["reason"] ?? "")")
        XCTAssertEqual(acted(backend), ["ax_1"])
        let again = try XCTUnwrap((transport.requests[1]["questions"] as? [String: [String: Any]])?["next"]?["criteria"] as? [String: String])
        XCTAssertNil(again["DONE"])
        // A switch whose state the text does not show would be turned back on that ground.
        let toggle = FakeBackend(trees: [observation(token: "t0", children: [button("ax_1", "Dark mode"), button("ax_2", "Help")]), observation(token: "t1", children: [button("ax_1", "Dark mode"), button("ax_2", "Help"), text("ax_3", ".")])])
        let unsure = FakeTransport { request, index in index == 1 ? answer(request, "DONE", verify: 0.5) : answer(request, "CLICK", target: "ax_1") }
        let kept = await runner(toggle, unsure).run(target: target, subtask: try subtask(), dryRun: false)
        XCTAssertEqual(kept["status"] as? String, "NEEDS_AGENT")
        XCTAssertEqual(acted(toggle), ["ax_1"])
    }

    func testAStepThatShowsNoEffectIsNotRepeatedUnlessTheGoalAsksForIt() async throws {
        // "Add to cart" told the server and not the page. Pressed until the model gave up, it put ten lamps in the cart.
        func run(_ again: Double?, _ steps: [String], extra: [String: Any] = [:]) async throws -> (pressed: [String], result: [String: Any], asked: [Bool]) {
            let page = ScriptedPage({ [self] _ in [item("a.0", "button", "Add to cart"), item("a.1", "button", "Add to cart"), item("a.2", "input", "Code", ["type": "text"])] }, isStill: true)
            let transport = FakeTransport { request, index in
                guard index < steps.count else { return answer(request, "DONE") }
                if steps[index] == "WAIT" { return answer(request, "WAIT") }
                return steps[index] == "a.2" ? answer(request, "SET_VALUE", target: "a.2", input: "input_0", submit: "ENTER", again: again) : answer(request, "CLICK", target: steps[index], again: again)
            }
            let result = try await onPage(page, transport, extra)
            return (page.pressed, result, transport.requests.map { ($0["questions"] as? [String: Any])?["repeat"] != nil })
        }
        for (steps, again) in [(["a.0", "a.0"], 0.1), (["a.0", "a.0"], nil), (["a.0", "WAIT", "a.0"], 0.55)] as [([String], Double?)] {
            let held = try await run(again, steps)
            XCTAssertEqual(held.pressed, ["a.0"], "\(steps)")
            XCTAssertEqual(held.result["status"] as? String, "NEEDS_AGENT")
            XCTAssertTrue((held.result["reason"] as? String)?.contains("\"Add to cart\" is not taken again") == true, "\(held.result["reason"] ?? "")")
        }
        let twice = try await run(0.9, ["a.0", "a.0"])
        XCTAssertEqual(twice.pressed, ["a.0", "a.0"], "two were asked for")
        XCTAssertEqual(twice.asked, [false, true, true])
        // Its twin is another control, though nothing tells the two apart.
        let twin = try await run(0.1, ["a.0", "a.1"])
        XCTAssertEqual(twin.pressed, ["a.0", "a.1"])
        // To set the same text again would, with Enter, send it again, and takes a yes to another question.
        let typed = try await run(0.9, ["a.2", "a.2"], extra: ["inputs": ["code": "7"]])
        XCTAssertEqual(typed.pressed, ["a.2"])
    }

    func testASlowEffectIsWaitedForBeforeTheRunIsGivenUp() async throws {
        // It came four seconds after the press. Given up a second too early, the caller has to find that out by itself.
        let before = observation(token: "t0", children: [button("ax_1", "Load cards"), button("ax_2", "Help")])
        let after = observation(token: "t1", children: [button("ax_1", "Load cards"), button("ax_2", "Help"), button("ax_3", "Supplier")])
        func run(_ trees: [String]) async throws -> (acted: [String], result: [String: Any], decisions: Int, sleeps: Int) {
            let backend = FakeBackend(trees: trees), sleeps = SleepLog()
            let transport = FakeTransport { request, index in index < 2 ? answer(request, "CLICK", target: "ax_1") : index == 2 ? answer(request, "CLICK", target: "ax_3") : answer(request, "DONE") }
            let result = await runner(backend, transport, sleeps: sleeps).run(target: target, subtask: try subtask(), dryRun: false)
            return (acted(backend), result, transport.requests.count, sleeps.all.count)
        }
        let slow = try await run([before, before, before, before, after])
        XCTAssertEqual(slow.acted, ["ax_1", "ax_3"], "\(slow.result["reason"] ?? "")")
        XCTAssertEqual((slow.result["history"] as? [[String: Any]])?.first?["state_changed"] as? Bool, true)
        let never = try await run([before])
        XCTAssertEqual(never.acted, ["ax_1"])
        XCTAssertEqual(never.decisions, 2, "to look again costs nothing, to ask again does")
        XCTAssertLessThanOrEqual(never.sleeps, 4)
        // Stopped in that time, it says so and not that the page did nothing.
        final class Stops: @unchecked Sendable { private let lock = NSLock(); private var n = 0; func press() { lock.withLock { n = 1 } }; var count: Int { lock.withLock { n } } }
        let stops = Stops(), backend = FakeBackend(trees: [before])
        let queue = ComputerUseHostQueue(lockURL: FileManager.default.temporaryDirectory.appendingPathComponent("mac-use-tests-\(UUID().uuidString)/computer-use.lock"))
        let stopped = await SubtaskRunner(backend: backend, transport: FakeTransport { request, _ in answer(request, "CLICK", target: "ax_1") }, queue: queue, sleep: { _ in stops.press() }, stopRequestCount: { stops.count })
            .run(target: target, subtask: try subtask(), dryRun: false)
        XCTAssertEqual(stopped["reason"] as? String, "stopped: the user pressed Esc twice")
        XCTAssertEqual(acted(backend), ["ax_1"])
    }

    func testARunStoppedWhileItWaitsSaysSoAndShowsTheLastScreen() async throws {
        // Told "no safe action", the agent would go on by hand although the user had just stopped it.
        final class Stops: @unchecked Sendable { private let lock = NSLock(); private var n = 0; func press() { lock.withLock { n = 1 } }; var count: Int { lock.withLock { n } } }
        let before = observation(token: "t0", children: [button("ax_1", "Load cards"), button("ax_2", "Help")])
        let after = observation(token: "t1", children: [button("ax_1", "Load cards"), button("ax_2", "Help"), button("ax_3", "Supplier")])
        for (trees, screen) in [([before], "Help"), ([before, before, after], "Supplier")] {
            let stops = Stops(), backend = FakeBackend(trees: trees)
            let queue = ComputerUseHostQueue(lockURL: FileManager.default.temporaryDirectory.appendingPathComponent("mac-use-tests-\(UUID().uuidString)/computer-use.lock"))
            let transport = FakeTransport { request, index in index == 0 ? answer(request, "CLICK", target: "ax_1") : answer(request, "BLOCKED") }
            let result = await SubtaskRunner(backend: backend, transport: transport, queue: queue, sleep: { _ in stops.press() }, stopRequestCount: { stops.count })
                .run(target: target, subtask: try subtask(), dryRun: false)
            XCTAssertEqual(result["status"] as? String, "NEEDS_AGENT")
            XCTAssertEqual(result["reason"] as? String, "stopped: the user pressed Esc twice")
            XCTAssertTrue((result["screen"] as? String)?.contains(screen) == true, "\(result["screen"] ?? "")")
            XCTAssertEqual(transport.requests.count, 2, "nothing is asked any more")
        }
    }

    func testNoVerdictIsGivenWhileThePageMayStillAnswerTheLastPress() async throws {
        // The cards came four seconds after the press. Only a second press was held back for that long: a model that
        // saw no way on, was not sure, or could not prove the end gave up after one second, in four runs of seven.
        let before = observation(token: "t0", children: [button("ax_1", "Load cards"), button("ax_2", "Help"), field("ax_4", "Note")])
        let after = observation(token: "t1", children: [button("ax_1", "Load cards"), button("ax_2", "Help"), field("ax_4", "Note"), button("ax_3", "Supplier")])
        let verdicts: [(String, @Sendable ([String: Any]) -> [String: Any])] = [
            ("no way on", { answer($0, "BLOCKED") }), ("not sure", { answer($0, "CLICK", target: "ax_2", confidence: 0.3) }),
            ("not proven", { answer($0, "DONE", verify: 0.1) }), ("needs a value", { answer($0, "NEEDS_INPUT", confidence: 0.4) }),
        ]
        for (name, verdict) in verdicts {
            for waits in [false, true] {
                func run(_ trees: [String]) async throws -> (acted: [String], result: [String: Any], decisions: Int, sleeps: Int) {
                    let backend = FakeBackend(trees: trees), sleeps = SleepLog()
                    let transport = FakeTransport { request, index in
                        let offered = (request["questions"] as? [String: [String: Any]])?["next"]?["criteria"] as? [String: String] ?? [:]
                        if index == 0 { return answer(request, "CLICK", target: "ax_1") }
                        if offered["ax_3"] != nil { return answer(request, "CLICK", target: "ax_3") }
                        return waits && index == 1 ? answer(request, "WAIT") : verdict(request)
                    }
                    let result = await runner(backend, transport, sleeps: sleeps).run(target: target, subtask: try subtask(["max_actions": 3]), dryRun: false)
                    return (acted(backend), result, transport.requests.count, sleeps.all.count)
                }
                let slow = try await run([before, before, before, before, after])
                XCTAssertEqual(Array(slow.acted.prefix(2)), ["ax_1", "ax_3"], "\(name), after a wait: \(waits): \(slow.result["reason"] ?? "")")
                let never = try await run([before])
                XCTAssertEqual(never.acted, ["ax_1"], name)
                XCTAssertLessThanOrEqual(never.sleeps, 5, "\(name): a page that does nothing is not waited for longer")
                XCTAssertNotEqual(never.result["status"] as? String, "SUBTASK_COMPLETE", name)
            }
        }
    }

    func testWhatCannotBeSeenIsNoEffectOfAPress() async throws {
        // A pressed AppKit button has an empty group in it that was not there before. Taken for the effect, a load of four
        // seconds was called complete at once.
        func board(_ token: String, isPressed: Bool, _ status: String) -> String {
            let load: [String: Any] = button("ax_1", "Load cards").merging(isPressed ? ["children": [["id": "ax_43", "role": "AXGroup"]]] : [:]) { $1 }
            return observation(token: token, children: [load, button("ax_2", "Help"), text("ax_3", status)])
        }
        let ready = board("t0", isPressed: false, "Ready"), pressed = board("t1", isPressed: true, "Ready"), loaded = board("t2", isPressed: true, "Cards loaded")
        func run(_ trees: [String]) async throws -> (result: [String: Any], acted: [String]) {
            let backend = FakeBackend(trees: trees)
            let transport = FakeTransport { request, index in index == 0 ? answer(request, "CLICK", target: "ax_1") : answer(request, "DONE") }
            return (await runner(backend, transport).run(target: target, subtask: try subtask(), dryRun: false), acted(backend))
        }
        let late = try await run([ready, pressed, pressed, pressed, loaded])
        XCTAssertEqual(late.result["status"] as? String, "SUBTASK_COMPLETE")
        XCTAssertTrue((late.result["screen"] as? String)?.contains("Cards loaded") == true, "complete only once it is there: \(late.result["screen"] ?? "")")
        XCTAssertEqual((late.result["history"] as? [[String: Any]])?.first?["state_changed"] as? Bool, true)
        XCTAssertEqual(late.result["reason"] as? String, "all verification criteria met")
        // To press it can be all that was asked, so that nothing came of it is for the caller to judge.
        let never = try await run([ready, pressed])
        XCTAssertEqual(never.result["status"] as? String, "SUBTASK_COMPLETE")
        XCTAssertEqual((never.result["history"] as? [[String: Any]])?.first?["state_changed"] as? Bool, false)
        XCTAssertTrue((never.result["reason"] as? String)?.contains("changed after \"Load cards\"") == true, "\(never.result["reason"] ?? "")")
        XCTAssertEqual(never.acted, ["ax_1"])
        // A window that opened is an effect, though this one stays as it was.
        let backend = FakeBackend(trees: [ready, pressed])
        backend.mutationNote = #"windows_opened: [{"target_window_id":9,"title":"Cards"}]"#
        let opened = await runner(backend, FakeTransport { request, index in index == 0 ? answer(request, "CLICK", target: "ax_1") : answer(request, "DONE") })
            .run(target: target, subtask: try subtask(), dryRun: false)
        XCTAssertEqual(opened["reason"] as? String, "all verification criteria met")
    }

    func testAPageThatDrawsTheSameAgainShowsNoEffectEither() async throws {
        // Every read has other refs. Taken for an effect, that let a silent button be pressed again and again.
        for names in [["Add to cart", "Help"], ["Add to cart", "Add to cart"]] {
            let page = ScriptedPage({ _ in [] }, isStill: true)
            page.draw = { [self] look in names.enumerated().map { item("a.\(look * 10 + $0)", "button", $1) } }
            let transport = FakeTransport { request, _ in
                answer(request, "CLICK", target: ((request["questions"] as? [String: [String: Any]])?["next"]?["criteria"] as? [String: String])?.filter { $0.value.contains("Add to cart") }.keys.min())
            }
            let result = try await onPage(page, transport)
            XCTAssertEqual(page.pressed.count, 1, "\(page.pressed)")
            XCTAssertTrue((result["reason"] as? String)?.contains("is not taken again") == true, "\(result["reason"] ?? "")")
        }
        // Nor is it called done before what the press was for has come.
        let slow = ScriptedPage({ _ in [] }, isStill: true)
        slow.draw = { [self] look in ["Load cards", "Help"].enumerated().map { item("a.\(look * 10 + $0)", "button", $1) } + (look > 4 ? [item("a.9", "button", "Supplier")] : []) }
        let loaded = try await onPage(slow, FakeTransport { request, index in index == 0 ? answer(request, "CLICK", target: "a.10") : answer(request, "DONE") })
        XCTAssertTrue((loaded["screen"] as? String)?.contains("Supplier") == true, "\(loaded["screen"] ?? "")")
        // Unsure, it looks once more; the control it then takes is the one that is there now.
        let unsure = ScriptedPage({ _ in [] })
        unsure.draw = { [self] look in ["Save", "Help"].enumerated().map { item("a.\(look * 10 + $0)", "button", $1) } }
        let doubtful = FakeTransport { request, index in
            let id = ((request["questions"] as? [String: [String: Any]])?["next"]?["criteria"] as? [String: String])?.first { $0.value.contains(index == 0 ? "Help" : "Save") }?.key
            return index > 3 ? answer(request, "DONE") : answer(request, "CLICK", target: id, confidence: index == 0 ? 0.95 : 0.45)
        }
        _ = try await onPage(unsure, doubtful, ["max_actions": 2])
        XCTAssertEqual(unsure.pressed.count, 2)
        XCTAssertEqual(unsure.stale, [], "no ref of an earlier drawing is used")
        // A page that was loaded anew is an effect, though it says the same: the next picture of a gallery.
        let gallery = ScriptedPage({ [self] actions in [item("\("abc".map { $0 }[min(actions, 2)]).0", "button", "Next"), item("\("abc".map { $0 }[min(actions, 2)]).1", "button", "Help")] }, isStill: true)
        let forth = FakeTransport { request, index in index == 0 ? answer(request, "CLICK", target: "a.0") : index == 1 ? answer(request, "CLICK", target: "b.0", again: 0.9) : answer(request, "DONE") }
        let third = try await onPage(gallery, forth)
        XCTAssertEqual(gallery.pressed, ["a.0", "b.0"])
        XCTAssertEqual(third["reason"] as? String, "all verification criteria met")
    }

    func testAStepIsNotTakenAgainJustBecauseTheScreenChanged() async throws {
        // The shop loaded the page anew after each "Add to cart", another had a clock on it. Either was taken for an
        // effect, so nothing held the next press back: 30 lamps in the cart.
        let documents = "abcdef".map { String($0) }
        func run(_ again: Double?, clock: Bool, presses: Int) async throws -> (pressed: Int, result: [String: Any], decisions: Int) {
            let page = ScriptedPage({ [self] actions in
                let document = clock ? "a" : documents[min(actions, 5)]
                return [item(document + ".0", "button", "Add to cart"), item(document + ".1", "a", "Careers")]
            }, isStill: true)
            if clock { page.text = { "Offer ends in \(100 - $0)" } }
            let transport = FakeTransport { request, _ in
                guard page.pressed.count < presses else { return answer(request, "DONE") }
                let offered = (request["questions"] as? [String: [String: Any]])?["next"]?["criteria"] as? [String: String]
                return answer(request, "CLICK", target: offered?.first { $0.value.contains("Add to cart") }?.key, again: again, effect: clock ? 0.02 : 0.98)
            }
            let result = try await onPage(page, transport)
            return (page.pressed.count, result, transport.requests.count)
        }
        for clock in [false, true] {
            for again in [0.55, nil, 62] {
                let held = try await run(again, clock: clock, presses: 30)
                XCTAssertEqual(held.pressed, 1, "clock: \(clock)")
                XCTAssertEqual(held.result["status"] as? String, "NEEDS_AGENT")
                XCTAssertTrue((held.result["reason"] as? String)?.contains("\"Add to cart\" is not taken again") == true, "\(held.result["reason"] ?? "")")
                XCTAssertFalse((held.result["reason"] as? String)?.contains("nothing on the screen changed") == true, "\(held.result["reason"] ?? "")")
            }
            let three = try await run(0.9, clock: clock, presses: 3)
            XCTAssertEqual(three.pressed, 3, "three were asked for, clock: \(clock)")
            XCTAssertLessThanOrEqual(three.decisions, clock ? 10 : 5, "a clock does not put each of them off again and again")
        }
    }

    func testTheSamePressNeedsAYesWhateverElseChanged() async throws {
        // A player that moves on, a card that counts down or the field that was pasted into made the press look like
        // another one. Nobody asked whether it is needed again, and it was taken until the budget was used up.
        let press = { (request: [String: Any], again: Double) in answer(request, "CLICK", target: "ax_1", again: again, effect: 0.02) }
        let cases: [(name: String, screen: (Int) -> [[String: Any]], decide: @Sendable ([String: Any], Double) -> [String: Any])] = [
            ("a slider moves on", { n in [self.button("ax_1", "Like"), ["id": "ax_2", "role": "AXSlider", "title": "Position", "value": "\(n)", "enabled": true]] }, press),
            ("the text beside it changes", { n in
                ["Lamp", "Sofa"].enumerated().map { ["id": "ax_7\($0)", "role": "AXRow", "children": [self.text("ax_6\($0)", "\($1), in \(["one", "two", "three", "four"][n % 4]) baskets"), self.button("ax_\($0 + 1)", "Add")]] }
            }, press),
            ("it was ticked", { n in [["id": "ax_1", "role": "AXCheckBox", "title": "Agree", "value": "\(n % 2)", "enabled": true]] }, press),
            ("it wrote into a field", { n in [self.field("ax_1", "Note", value: String(repeating: "x", count: n))] }, { answer($0, "HOTKEY", hotkey: "MOD+V", again: $1, effect: 0.98) }),
        ]
        for (name, screen, decide) in cases {
            for again in [0.02, 0.9] {
                let backend = FakeBackend(trees: (0...30).map { observation(token: "t\($0)", children: screen($0)) })
                let transport = FakeTransport { request, _ in decide(request, again) }
                let result = await runner(backend, transport).run(target: target, subtask: try subtask(["max_actions": 3, "shortcuts": ["MOD+V": "Paste"]]), dryRun: false)
                XCTAssertEqual(backend.mutations.count, again > 0.6 ? 3 : 1, "\(name): \(result["reason"] ?? "")")
            }
        }
        // The next row has taken the place of the one that is done. That is no second time, and nobody has to be asked. Of
        // the first three mails the third stayed where it was, because the list was as long as before.
        let rows = { (names: [String]) in names.enumerated().map { (index, name) -> [String: Any] in ["id": "ax_7\(index)", "role": "AXRow", "children": [self.text("ax_6\(index)", name), self.button("ax_\(index + 1)", "Done")]] } }
        for lists in [[["Ana", "Bruno", "Carla"], ["Bruno", "Carla"], ["Carla"]], [["Mail 1", "Mail 2", "Mail 3"], ["Mail 2", "Mail 3", "Mail 4"], ["Mail 3", "Mail 4", "Mail 5"]]] {
            let list = FakeBackend(trees: lists.enumerated().map { observation(token: "t\($0)", children: rows($1)) })
            let transport = FakeTransport { request, index in index < 2 ? answer(request, "CLICK", target: "ax_1") : answer(request, "DONE") }
            let result = await runner(list, transport).run(target: target, subtask: try subtask(), dryRun: false)
            XCTAssertEqual(acted(list), ["ax_1", "ax_1"], "\(result["reason"] ?? "")")
        }
        // On a page the button of the next row is another one, or the page was drawn anew.
        for isDrawnAnew in [false, true] {
            let page = ScriptedPage({ [self] actions in
                (actions..<actions + 3).map { item(isDrawnAnew ? "\(actions)a.\($0)" : "a.\($0)", "button", "Archive", ["place": "Mail \($0)"]) }
            }, isStill: true)
            let transport = FakeTransport { request, index in
                index < 3 ? answer(request, "CLICK", target: isDrawnAnew ? "\(index)a.\(index)" : "a.\(index)") : answer(request, "DONE")
            }
            let result = try await onPage(page, transport)
            XCTAssertEqual(page.pressed.count, 3, "drawn anew: \(isDrawnAnew): \(result["reason"] ?? "")")
        }
    }

    func testAStepWhoseEffectWasNeverSeenIsAskedAboutLaterToo() async throws {
        // "Add to cart", "Refresh", "Add to cart": the advert had other words each time, so the screen was never the same
        // as before and the second lamp went into the cart unasked. A list that got longer is an effect that was seen.
        let adverts = ["Try our tea", "Blue lamps are here", "Fly to Oslo", "Learn to sing"]
        for isSeen in [false, true] {
            let page = ScriptedPage({ [self] _ in [item("a.0", "button", "Add to cart"), item("a.1", "button", "Refresh")] }, isStill: true)
            page.text = { adverts[$0 % 4] }
            let transport = FakeTransport { request, _ in
                page.pressed.count < 3 ? answer(request, "CLICK", target: ["a.0", "a.1", "a.0"][page.pressed.count], effect: isSeen ? 0.98 : 0.02) : answer(request, "DONE")
            }
            let result = try await onPage(page, transport)
            XCTAssertEqual(page.pressed, isSeen ? ["a.0", "a.1", "a.0"] : ["a.0", "a.1"], "\(result["reason"] ?? "")")
        }
        // Nor does a player that moves on in between make another step of it.
        let song = FakeBackend(trees: (0...30).map { n in
            observation(token: "t\(n)", children: [button("ax_1", "Add to playlist"), button("ax_2", "Like"), ["id": "ax_3", "role": "AXSlider", "title": "Position", "value": "\(n)", "enabled": true]])
        })
        let transport = FakeTransport { request, _ in
            let taken = (((request["state"] as? [String: Any])?["history"] as? [[String: Any]]) ?? []).count
            return answer(request, "CLICK", target: taken == 1 ? "ax_2" : "ax_1", effect: 0.02)
        }
        let result = await runner(song, transport).run(target: target, subtask: try subtask(["max_actions": 5]), dryRun: false)
        XCTAssertEqual(acted(song), ["ax_1", "ax_2"], "\(result["reason"] ?? "")")
    }

    func testAClockIsNotTakenForTheEffectOfAPress() async throws {
        // Seconds that count down let a press pass for answered at once, so the answer that came after four was never seen.
        func screen(_ look: Int, _ answer: String?) -> String {
            observation(token: "t\(look)", children: [button("ax_1", "Save"), button("ax_2", "Help"), text("ax_3", "Session ends in \(60 - look)")] + (answer.map { [text("ax_4", $0)] } ?? []))
        }
        func run(_ trees: [String], verify: Double) async throws -> (result: [String: Any], decisions: Int, sleeps: Int, acted: [String]) {
            let backend = FakeBackend(trees: trees), sleeps = SleepLog()
            let transport = FakeTransport { request, index in
                if index == 0 { return answer(request, "CLICK", target: "ax_1") }
                let isSaved = ((request["state"] as? [String: Any])?["screen"] as? String)?.contains("Saved") == true
                return answer(request, "DONE", verify: isSaved ? 0.97 : verify, effect: isSaved ? 0.98 : 0.02)
            }
            let result = await runner(backend, transport, sleeps: sleeps).run(target: target, subtask: try subtask(), dryRun: false)
            return (result, transport.requests.count, sleeps.all.count, acted(backend))
        }
        for verify in [0.1, 0.97] {
            let late = try await run((0...4).map { screen($0, $0 == 4 ? "Saved" : nil) }, verify: verify)
            XCTAssertEqual(late.result["reason"] as? String, "all verification criteria met")
            XCTAssertTrue((late.result["screen"] as? String)?.contains("Saved") == true, "\(late.result["screen"] ?? "")")
            let never = try await run((0...40).map { screen($0, nil) }, verify: verify)
            XCTAssertEqual(never.result["status"] as? String, verify > 0.9 ? "SUBTASK_COMPLETE" : "NEEDS_AGENT")
            XCTAssertLessThanOrEqual(never.sleeps, 4, "it is not waited for for ever")
            XCTAssertLessThanOrEqual(never.decisions, verify > 0.9 ? 3 : 5, "and the model is not asked at every second")
            XCTAssertEqual(never.acted, ["ax_1"])
            if verify > 0.9 { XCTAssertTrue((never.result["reason"] as? String)?.contains("after \"Save\" does not look like its effect") == true, "\(never.result["reason"] ?? "")") }
        }
    }

    func testTheModelIsToldWhatTheLastStepChanged() async throws {
        // Told only that something had changed it could not tell an effect from an advert, and proved the end of 8 of 24
        // goals that were reached; told what, of 23. An id that is no longer on the page made it press the button again.
        func state(_ transport: FakeTransport, _ index: Int) throws -> [String: Any] { try XCTUnwrap(transport.requests[index]["state"] as? [String: Any]) }
        let shop: [[[String: Any]]] = [
            [item("a.0", "button", "Add to cart"), item("a.1", "a", "Lamp for hunter2"), item("a.2", "button", "Delete account")],
            [item("b.0", "a", "Go to the cart"), item("b.1", "a", "Lamp for hunter2"), item("b.2", "button", "Delete my cart")],
        ]
        let page = ScriptedPage({ shop[min($0, 1)] }, isStill: true)
        let transport = FakeTransport { request, index in index == 0 ? answer(request, "CLICK", target: "a.0") : answer(request, index == 1 ? "WAIT" : "DONE") }
        _ = try await onPage(page, transport, ["inputs": ["password": "hunter2"], "secret_inputs": ["password"]])
        XCTAssertNil(try state(transport, 0)["changed_by_last_step"], "no step was taken yet")
        for index in [1, 2] {
            let told = try state(transport, index)
            XCTAssertEqual(told["changed_by_last_step"] as? [String: [String]], ["gone": ["button \"Add to cart\""], "new": ["a \"Go to the cart\""]],
                           "without ids, what stayed, and controls that are withheld; after a wait it is still that of the press")
            let history = try XCTUnwrap(told["history"] as? [[String: Any]])
            XCTAssertEqual(history[0]["target_name"] as? String, "Add to cart")
            XCTAssertNil(history[0]["target"], "the button is gone")
        }
        // Still there, the button keeps its id; and a page that was loaded anew says so.
        let same = ScriptedPage({ [self] actions in [item("a.0", "button", "Add"), item("a.1", "button", "Help"), item("\(actions)c.0", "a", "Lamp")] }, isStill: true)
        let again = FakeTransport { request, index in index == 0 ? answer(request, "CLICK", target: "a.0") : answer(request, "DONE") }
        _ = try await onPage(same, again)
        XCTAssertEqual((try state(again, 1)["history"] as? [[String: Any]])?.first?["target"] as? String, "a.0")
        XCTAssertEqual(try state(again, 1)["changed_by_last_step"] as? String, "The same rows, loaded anew or in another order")
        // A dialog covers all that is behind it, and is often the last thing on the page.
        let covering = ScriptedPage({ [self] actions in
            (0..<14).map { item("a.\($0)", "button", "Item \($0)", ["covered": actions > 0]) } + (actions > 0 ? [item("a.20", "dialog", "Your session ended")] : [])
        }, isStill: true)
        let behind = FakeTransport { request, index in index == 0 ? answer(request, "CLICK", target: "a.0") : answer(request, "DONE") }
        _ = try await onPage(covering, behind)
        XCTAssertEqual(try state(behind, 1)["changed_by_last_step"] as? [String: [String]], ["gone": [], "new": ["dialog \"Your session ended\""]])
        // Not told that a step can work without a sign, the fallback model took it again instead of going on in 8 of 22
        // cases: after "Multiply" a calculator still shows the 12.
        let silent = FakeTransport { request, index in index == 0 ? answer(request, "CLICK", target: "a.0") : answer(request, "DONE") }
        _ = try await onPage(ScriptedPage({ [self] _ in [item("a.0", "button", "Add"), item("a.1", "button", "Help")] }, isStill: true), silent)
        XCTAssertEqual(try state(silent, 1)["changed_by_last_step"] as? String, "Nothing that can be seen. The step may have worked all the same")
    }

    func testTextThatIsOnlyInThePixelsIsAnEffectToo() async throws {
        // Without a labelled control the window is read as a picture, and there was no other sign of what the shortcut did.
        let backend = FakeBackend(trees: (1...3).map { observation(token: "t\($0)", children: [], ocr: "Page \($0)") })
        let transport = FakeTransport { request, index in index < 1 ? answer(request, "HOTKEY", hotkey: "MOD+N") : answer(request, "DONE") }
        let result = await runner(backend, transport).run(target: target, subtask: try subtask(), dryRun: false)
        XCTAssertEqual(result["reason"] as? String, "all verification criteria met")
        XCTAssertEqual((result["history"] as? [[String: Any]])?.first?["state_changed"] as? Bool, true)
        XCTAssertEqual((transport.requests[1]["state"] as? [String: Any])?["changed_by_last_step"] as? [String: [String]], ["gone": ["Page 1"], "new": ["Page 2"]])
    }

    func testOnlyAnUnansweredPressIsWaitedFor() async throws {
        // Three seconds more on every honest "there is no way on" would make each refusal slow.
        let before = observation(token: "t0", children: [button("ax_1", "Next"), button("ax_2", "Help")])
        let after = observation(token: "t1", children: [button("ax_1", "Next"), button("ax_2", "Help"), text("ax_3", "Page 2")])
        func sleeps(_ trees: [String], _ first: String) async throws -> Int {
            let log = SleepLog()
            let transport = FakeTransport { request, index in index == 0 && first == "CLICK" ? answer(request, "CLICK", target: "ax_1") : answer(request, "BLOCKED") }
            _ = await runner(FakeBackend(trees: trees), transport, sleeps: log).run(target: target, subtask: try subtask(), dryRun: false)
            return log.all.count
        }
        let atOnce = try await sleeps([before], "BLOCKED")
        XCTAssertEqual(atOnce, 0, "nothing was pressed yet")
        let answered = try await sleeps([before, after], "CLICK")
        XCTAssertEqual(answered, 1, "the press had its effect, so one more look is enough")
        // A page that changes all the time must not be looked at for ever either.
        let ticking = (0...60).map { observation(token: "t\($0)", children: [button("ax_1", "Next"), button("ax_2", "Help"), text("ax_3", "Tick \($0)")]) }
        let restless = try await sleeps(ticking, "CLICK")
        XCTAssertLessThanOrEqual(restless, 2)
        // A new window is the effect, though the one that is watched stays as it was.
        let backend = FakeBackend(trees: [before]), log = SleepLog()
        backend.mutationNote = #"windows_opened: [{"title":"Second"}]"#
        let opened = FakeTransport { request, index in index == 0 ? answer(request, "CLICK", target: "ax_1") : answer(request, "DONE") }
        let result = await runner(backend, opened, sleeps: log).run(target: target, subtask: try subtask(), dryRun: false)
        XCTAssertEqual(result["status"] as? String, "SUBTASK_COMPLETE")
        XCTAssertEqual((result["history"] as? [[String: Any]])?.first?["windows_opened"] as? String, #"[{"title":"Second"}]"#)
        XCTAssertEqual(log.all.count, 0)
    }

    func testAListThatDidNotTakeAValueMayStillBeOpened() async throws {
        // The same control, but another step.
        let page = ScriptedPage({ [self] _ in [item("a.0", "combobox", "Country"), item("a.1", "button", "Help")] }, isStill: true)
        let transport = FakeTransport { request, index in
            index == 0 ? answer(request, "SET_VALUE", target: "a.0", input: "input_0") : index == 1 ? answer(request, "CLICK", target: "a.0") : answer(request, "DONE")
        }
        let result = try await onPage(page, transport, ["inputs": ["country": "Brazil"]])
        XCTAssertEqual(page.pressed, ["a.0", "a.0"])
        XCTAssertEqual(result["status"] as? String, "SUBTASK_COMPLETE", "\(result["reason"] ?? "")")
    }

    func testAnEffectThatComesLateCountsForTheStep() async throws {
        // The cards came 700 ms after the press. The history went on saying that it had changed nothing, so the model
        // loaded them again instead of opening one.
        let before = observation(token: "t0", children: [button("ax_1", "Load cards"), button("ax_2", "Help")])
        let after = observation(token: "t1", children: [button("ax_1", "Load cards"), button("ax_2", "Help"), button("ax_3", "Supplier")])
        for second in ["WAIT", "CLICK"] {
            let transport = FakeTransport { request, index in
                index == 0 ? answer(request, "CLICK", target: "ax_1") : index == 1 ? answer(request, second, target: "ax_1") : answer(request, "DONE")
            }
            let backend = FakeBackend(trees: [before, before, after])
            _ = await runner(backend, transport).run(target: target, subtask: try subtask(), dryRun: false)
            let history = try XCTUnwrap((transport.requests[2]["state"] as? [String: Any])?["history"] as? [[String: Any]])
            XCTAssertEqual(history.first?["target_name"] as? String, "Load cards")
            XCTAssertEqual(history.first?["state_changed"] as? Bool, true, second)
            XCTAssertEqual((transport.requests[2]["state"] as? [String: Any])?["changed_by_last_step"] as? [String: [String]], ["gone": [], "new": ["AXButton \"Supplier\""]], second)
            XCTAssertEqual(acted(backend), ["ax_1"], second)
        }
    }

    func testAFormIsNotSentASecondTimeWhenDoneCannotBeProven() async throws {
        // One value had no field, so the goal never looked complete: the run went back, filled in the form and sent it
        // again, up to five times. The page is loaded anew each time, so its ids and some of its text are others.
        func client(_ page: String) -> [[String: Any]] { [item(page + ".0", "input", "Name", ["type": "text"]), item(page + ".1", "button", "Save")] }
        for again in ["SET_VALUE", "CLICK"] {
            let page = ScriptedPage { [self] count in count < 2 ? client("a") : count == 2 ? [item("b.0", "a", "Back"), item("b.1", "a", "Home")] : client("c") }
            let transport = FakeTransport { request, index in
                switch index {
                case 0: answer(request, again, target: again == "CLICK" ? "a.1" : "a.0", input: "input_0")
                case 1: answer(request, "CLICK", target: "a.1", again: 0.9)
                case 2: answer(request, "DONE", verify: 0.1)
                case 3: answer(request, "CLICK", target: "b.0")
                default: answer(request, again, target: again == "CLICK" ? "c.1" : "c.0", input: "input_0")
                }
            }
            let result = try await onPage(page, transport, ["inputs": ["name": "Ana"]])
            XCTAssertEqual(result["status"] as? String, "NEEDS_AGENT", again)
            XCTAssertTrue((result["reason"] as? String)?.contains("verification criterion not met") == true, "what is missing: \(result["reason"] ?? "")")
            XCTAssertTrue((result["reason"] as? String)?.contains("was done before") == true, "\(result["reason"] ?? "")")
            XCTAssertEqual(page.pressed, [again == "CLICK" ? "a.1" : "a.0", "a.1", "b.0"], again)
        }
    }

    func testTheSameButtonIsPressedAgainForAnotherItemOfTheGoal() async throws {
        // "Add the lamp and the sofa": called done after the lamp, found to be not, and the button for the sofa is the same.
        func run(_ once: Double?, planned: Bool = false) async throws -> (pressed: [String], result: [String: Any], asked: [Bool]) {
            let shop: [[[String: Any]]] = [
                [item("a.0", "button", "Add to cart"), item("a.1", "a", "Home")], [item("a.0", "button", "Add to cart"), item("a.1", "a", "Home")],
                [item("b.0", "a", "Lamp"), item("b.1", "a", "Sofa"), item("c.0", "button", "Add to cart")], [item("c.0", "button", "Add to cart"), item("c.1", "a", "Home")], [item("c.0", "button", "Add to cart"), item("c.1", "a", "Home")],
            ]
            let page = ScriptedPage { shop[min($0, 4)] }
            let transport = FakeTransport { request, index in
                switch index {
                case 0: answer(request, "CLICK", target: "a.0")
                case 1: answer(request, "DONE", verify: 0.1)
                case 2: answer(request, "CLICK", target: "a.1")
                case 3: answer(request, "CLICK", target: "b.1", then: planned ? ["c.0"] : [])
                case 4: answer(request, "CLICK", target: "c.0", once: once)
                default: answer(request, "DONE")
                }
            }
            let result = try await onPage(page, transport)
            return (page.pressed, result, transport.requests.map { ($0["questions"] as? [String: Any])?["once_0"] != nil })
        }
        for planned in [false, true] {
            let sofa = try await run(0.97, planned: planned)
            XCTAssertEqual(sofa.pressed, ["a.0", "a.1", "b.1", "c.0"], "planned ahead: \(planned)")
            XCTAssertEqual(sofa.result["status"] as? String, "SUBTASK_COMPLETE", "\(sofa.result["reason"] ?? "")")
            XCTAssertEqual(sofa.asked, [false, false, false, true, true, true], "asked about a step that was done and is not the last one")
            for once in [0.84, nil] {
                let lamp = try await run(once, planned: planned)
                XCTAssertEqual(lamp.pressed, ["a.0", "a.1", "b.1"])
                XCTAssertTrue((lamp.result["reason"] as? String)?.contains("was done before") == true, "\(lamp.result["reason"] ?? "")")
            }
        }
    }

    func testAMessageIsNotSentAgainBecauseItsFieldIsEmptyAgain() async throws {
        // Send emptied the field and showed nothing else. An empty field asks to be filled in, so the message was typed
        // and sent six times, and neither of the two steps was the last one when it was taken again.
        func run(_ once: Double?, enter: Bool = false, keepsText: Bool = false, times: Int = 6, inputs: [String: String] = ["message": "at ten"]) async throws -> (sent: Int, result: [String: Any], questions: [String]) {
            final class Chat: @unchecked Sendable { var text = "", sent = 0 }
            let chat = Chat()
            let page = ScriptedPage({ [self] _ in [item("a.0", "input", "Message", ["type": "text", "value": chat.text]), item("a.1", "button", "Send")] }, act: { _, arguments in
                if arguments["ref"] as? String == "a.0" { chat.text = arguments["text"] as? String ?? "" } else if !chat.text.isEmpty { chat.sent += 1; if !keepsText { chat.text = "" } }
                return ["ok": true]
            }, isStill: true)
            page.text = { _ in "Message: \(chat.text)" }
            let transport = FakeTransport { request, _ in
                if chat.sent == times { return answer(request, "DONE") }
                return chat.text.isEmpty || keepsText ? answer(request, "SET_VALUE", target: "a.0", input: "input_\(chat.sent % inputs.count)", submit: enter ? "ENTER" : "NONE", once: once) : answer(request, "CLICK", target: "a.1", once: once)
            }
            let result = try await onPage(page, transport, ["inputs": inputs, "allowed_risks": ["send"]])
            let asked = transport.requests.compactMap { ($0["questions"] as? [String: [String: Any]])?["once_0"]?["instructions"] as? String }
            return (chat.sent, result, asked)
        }
        for once in [0.84, nil] {
            for enter in [false, true] {
                let held = try await run(once, enter: enter)
                XCTAssertEqual(held.sent, 1, "with Enter: \(enter)")
                XCTAssertEqual(held.result["status"] as? String, "NEEDS_AGENT")
                XCTAssertTrue((held.result["reason"] as? String)?.contains("\"Message\" is not taken again") == true, "\(held.result["reason"] ?? "")")
            }
        }
        // Nor because the field still holds it: Enter sent it all the same.
        let kept = try await run(0.02, enter: true, keepsText: true)
        XCTAssertEqual(kept.sent, 1, "\(kept.result["reason"] ?? "")")
        // Nor because the caller has another name for the same text.
        let named = try await run(0.02, enter: true, inputs: ["message": "at ten", "text": "at ten"])
        XCTAssertEqual(named.sent, 1, "\(named.result["reason"] ?? "")")
        let entered = try await run(0.85, enter: true, times: 2)
        XCTAssertEqual(entered.sent, 2, "a goal can ask for two: \(entered.result["reason"] ?? "")")
        let twice = try await run(0.85, times: 2)
        XCTAssertEqual(twice.sent, 2, "\(twice.result["reason"] ?? "")")
        XCTAssertTrue(twice.questions.first?.contains("done before: Set input \"Message\" to input_0") == true, "it is asked about the step itself: \(twice.questions)")
    }

    func testAnyKeyOfAKeypadCanBePressedAgain() async throws {
        // On a keypad every key but the last was pressed on a screen that says the same but for its numbers. Asked about
        // three of them only, the model could not say that a fourth is needed once more, and the number stayed half dialled.
        final class Phone: @unchecked Sendable { var dialled = "" }
        let phone = Phone(), number = Array("12345678909876543210")
        let page = ScriptedPage({ [self] _ in "0123456789".map { item("a.\($0)", "button", String($0)) } }, act: { _, arguments in
            phone.dialled += (arguments["ref"] as? String ?? "").suffix(1)
            return ["ok": true]
        }, isStill: true)
        page.text = { _ in "Number: \(phone.dialled)" }
        let transport = FakeTransport { request, _ in
            phone.dialled.count < number.count ? answer(request, "CLICK", target: "a.\(number[phone.dialled.count])", again: 0.9, once: 0.9) : answer(request, "DONE")
        }
        let result = try await onPage(page, transport)
        XCTAssertEqual(phone.dialled, String(number), "\(result["reason"] ?? "")")
        for request in transport.requests { XCTAssertLessThanOrEqual((request["questions"] as? [String: Any])?.count ?? 0, 16) }
    }

    func testAStepThatThereIsNoRoomToAskAboutIsAskedAboutOnItsOwn() async throws {
        // Eight criteria, a constraint, a field and a clock take every question of a request, and an option of a long list
        // is known only once it was asked for. Neither may be held back only because nobody was asked, nor go unasked.
        final class Escape: @unchecked Sendable { var presses = 0 }
        func run(_ once: Double?, _ steps: [String], _ items: [[String: Any]], _ extra: [String: Any], stopsAt: Int? = nil) async throws -> (pressed: [String], result: [String: Any], alone: [[String: Any]]) {
            let page = ScriptedPage({ _ in items }, isStill: true), escape = Escape()
            page.text = { "Look \($0)" }
            let transport = FakeTransport(beside: { request in
                let questions = request["questions"] as? [String: Any] ?? [:]
                guard questions["once_0"] != nil else { return form(request, ["Country": "option_7"]) }
                return ["answers": once.map { ["once_0": ["noul": $0]] } ?? [:]]
            }) { request, index in
                guard index < steps.count else { return answer(request, "DONE") }
                if index == stopsAt { escape.presses = 1 }
                return answer(request, "CLICK", target: steps[index], again: 0.9)
            }
            let result = await SubtaskRunner(backend: FakeBackend(trees: [""]), browser: page, transport: transport, sleep: { _ in }, stopRequestCount: { escape.presses })
                .run(target: nil, subtask: try subtask(extra), dryRun: false)
            return (page.pressed, result, transport.besides.compactMap { $0["questions"] as? [String: Any] }.filter { $0["once_0"] != nil })
        }
        let full: [String: Any] = ["verification": (1...8).map { "Check \($0)" }, "constraints": ["Stay here"], "inputs": ["note": "x"]]
        let buttons = [item("a.0", "button", "Save"), item("a.1", "button", "Refresh"), item("a.2", "input", "Note", ["type": "text"]), item("a.3", "a", "Click here to send us all of your comments now")]
        let countries = [item("a.0", "select", "Country", ["value": "Choose", "options": (0..<80).map { ["text": "Country \($0)"] }]), item("a.1", "button", "Refresh")]
        for (steps, items, extra) in [(["a.0", "a.1", "a.0"], buttons, full), (["a.0=choose", "a.1", "a.0=choose"], countries, [:])] {
            let pressed = steps.map { String($0.prefix(3)) }
            for once in [0.84, nil] {
                let held = try await run(once, steps, items, extra)
                XCTAssertEqual(held.pressed, Array(pressed.prefix(2)), "\(held.result["reason"] ?? "")")
                XCTAssertTrue((held.result["reason"] as? String)?.contains("was done before") == true, "\(held.result["reason"] ?? "")")
            }
            let taken = try await run(0.9, steps, items, extra)
            XCTAssertEqual(taken.pressed, pressed, "\(taken.result["reason"] ?? "")")
            XCTAssertEqual(taken.alone.count, 1, "only when that very step comes up again")
        }
        let list = try await run(0.9, ["a.0=choose", "a.1", "a.0=choose"], countries, [:])
        XCTAssertTrue(((list.alone.first?["once_0"] as? [String: Any])?["instructions"] as? String)?.contains("Country 7") == true, "it says which option")
        let stopped = try await run(0.9, ["a.0", "a.1", "a.0"], buttons, full, stopsAt: 2)
        XCTAssertEqual(stopped.alone.count, 0, "nobody waits for an answer that can no longer be used")
        XCTAssertEqual(stopped.pressed, ["a.0", "a.1"])
    }

    /// A list that shows three items and fills up again when one is archived, like an inbox.
    private func inbox(_ goal: String, plan: Int, every: Double? = 0.02, extra: [String: Any] = [:]) async throws -> (archived: Int, reason: String, transport: FakeTransport) {
        let page = ScriptedPage({ [self] actions in
            (actions..<actions + 3).flatMap { [item("a.\($0)", "button", "Archive", ["place": "Mail \($0) hunter2 Delete mail \($0)"]), item("b.\($0)", "button", "Delete mail \($0)")] }
        })
        let transport = FakeTransport { request, _ in
            let done = page.pressed.count
            guard done < 20 else { return answer(request, "DONE") }
            return answer(request, "CLICK", target: "a.\(done)", then: (1..<plan).map { "a.\(done + $0)" }, again: 0.9, every: every)
        }
        let result = try await onPage(page, transport, ["goal": goal, "max_actions": 14, "inputs": ["password": "hunter2"], "secret_inputs": ["password"]].merging(extra) { $1 })
        return (page.pressed.count, result["reason"] as? String ?? "", transport)
    }

    func testTheModelIsToldWhichItemAStepWasFor() async throws {
        // Three times "Archive" does not tell which three. Asked for the first three mails it archived five, and with more
        // than ten steps, all it was shown, it could not know the number at all.
        let transport = try await inbox("Archive 14 mails", plan: 1).transport
        let last = try XCTUnwrap(transport.requests.last?["state"] as? [String: Any])
        let history = try XCTUnwrap(last["history"] as? [[String: Any]])
        XCTAssertEqual(history.count, 14)
        XCTAssertEqual(history.compactMap { $0["in"] as? String }, (0..<14).map { "Mail \($0) [secret] " }, "without secrets and controls that are withheld")
        // A control that is the only one of its name needs no place.
        let page = ScriptedPage({ [self] _ in [item("a.0", "button", "Save"), item("a.1", "button", "Help")] })
        let single = FakeTransport { request, index in index == 0 ? answer(request, "CLICK", target: "a.0") : answer(request, "DONE") }
        _ = try await onPage(page, single)
        XCTAssertEqual(((single.requests[1]["state"] as? [String: Any])?["history"] as? [[String: Any]])?.first?.keys.contains("in"), false)
    }

    func testMoreItemsArePlannedOnlyWhenTheGoalAsksForEveryOne() async throws {
        // A plan went past the number of the goal in 23 of 438 decisions, and a mail too many is not brought back.
        for (every, isPlanned) in [(0.94, false), (nil, false), (0.96, true)] as [(Double?, Bool)] {
            let (archived, reason, transport) = try await inbox("Archive the mails", plan: 3, every: every, extra: ["max_actions": 9])
            XCTAssertEqual(archived, 9, reason)
            // The first plan is made before anything was archived. It is counted with the goal, and stays.
            XCTAssertEqual(transport.requests.count, isPlanned ? 4 : 1 + 6 + 1, "every: \(every ?? -1)")
        }
        // Another button may follow. It is not one more of the same.
        let other = ScriptedPage({ [self] actions in [item("a.\(actions)", "button", "Archive", ["place": "Mail \(actions)"]), item("a.90", "button", "Archive", ["place": "Mail 90"]), item("b.0", "button", "Refresh")] })
        let transport = FakeTransport { request, index in
            index == 0 ? answer(request, "CLICK", target: "a.0") : index == 1 ? answer(request, "CLICK", target: "a.1", then: ["b.0"], again: 0.9) : answer(request, "DONE")
        }
        _ = try await onPage(other, transport)
        XCTAssertEqual(other.pressed, ["a.0", "a.1", "b.0"])
        XCTAssertEqual(transport.requests.count, 3)
    }

    func testChoosingARowOfAListIsSeen() async throws {
        let list = { [self] (token: String, chosen: Int?) in
            observation(token: token, children: ["Ana", "Bruno"].enumerated().map { index, name -> [String: Any] in
                let state: [String: Any] = index == chosen ? ["selected": true] : [:]
                let cell: [String: Any] = ["id": "ax_1\(index)", "role": "AXCell", "children": [text("ax_2\(index)", name)]]
                return ["id": "ax_3\(index)", "role": "AXRow", "children": [cell.merging(state) { $1 }]].merging(state) { $1 }
            })
        }
        let backend = FakeBackend(trees: [list("t0", nil), list("t1", 1)])
        let transport = FakeTransport { request, index in index == 0 ? answer(request, "CLICK", target: "ax_11") : answer(request, "DONE") }
        let result = await runner(backend, transport).run(target: target, subtask: try subtask(), dryRun: false)
        XCTAssertEqual(try offered(transport)["ax_11"], "Press AXCell \"\" in \"Bruno\"")
        XCTAssertEqual(result["reason"] as? String, "all verification criteria met")
        XCTAssertEqual((transport.requests.last?["state"] as? [String: Any])?["changed_by_last_step"] as? [String: [String]], ["gone": ["AXCell \"\""], "new": ["AXCell \"\" selected"]])
        // It has no title, so its text tells which one it was.
        let asked = (transport.requests.last?["questions"] as? [String: [String: Any]])?["repeat"]?["instructions"] as? String
        XCTAssertTrue(asked?.hasPrefix("The last step was \"Bruno\"") == true, asked ?? "")
    }

    func testALinkThatActsIsNotFollowedTwiceEither() async throws {
        // In many shops "Add to cart" is a link. By way of the start page it was a new one, and a second lamp in the cart.
        let page = ScriptedPage { [self] count in
            [[item("a.0", "a", "Add to cart"), item("a.1", "a", "Home")], [item("a.0", "a", "Add to cart"), item("a.1", "a", "Home")], [item("b.0", "a", "Lamp"), item("b.1", "a", "Sofa")], [item("c.0", "a", "Add to cart"), item("c.1", "a", "Home")]][min(count, 3)]
        }
        let transport = FakeTransport { request, index in
            switch index {
            case 0: answer(request, "CLICK", target: "a.0")
            case 1: answer(request, "DONE", verify: 0.1)
            case 2: answer(request, "CLICK", target: "a.1")
            case 3: answer(request, "CLICK", target: "b.0")
            default: answer(request, "CLICK", target: "c.0")
            }
        }
        let result = try await onPage(page, transport)
        XCTAssertEqual(page.pressed, ["a.0", "a.1", "b.0"])
        XCTAssertTrue((result["reason"] as? String)?.contains("\"Add to cart\" was done before") == true, "\(result["reason"] ?? "")")
    }

    func testAForgottenStepMayUseAControlAgainOnAnotherState() async throws {
        // Hugo was marked as read and Vera forgotten. The same button is right for her, because another box is on.
        let page = ScriptedPage { [self] count in
            [item("a.0", "input", "Hugo", ["type": "checkbox", "on": count == 1]), item("a.1", "input", "Vera", ["type": "checkbox", "on": count == 3]), item("a.2", "button", "Mark as read")]
        }
        let transport = FakeTransport { request, index in
            switch index {
            case 0: answer(request, "CLICK", target: "a.0")
            case 1, 4: answer(request, "CLICK", target: "a.2")
            case 2: answer(request, "DONE", verify: 0.1)
            case 3: answer(request, "CLICK", target: "a.1")
            default: answer(request, "DONE")
            }
        }
        let result = try await onPage(page, transport)
        XCTAssertEqual(result["status"] as? String, "SUBTASK_COMPLETE", "\(result["reason"] ?? "")")
        XCTAssertEqual(page.pressed, ["a.0", "a.2", "a.1", "a.2"])

        // Nor is one of several that look alike the one that was pressed.
        let twins = ScriptedPage { [self] _ in [item("a.0", "button", "Add"), item("a.1", "button", "Add"), item("a.2", "button", "Help")] }
        let forgotten = FakeTransport { request, index in
            index == 0 ? answer(request, "CLICK", target: "a.0") : index == 1 ? answer(request, "DONE", verify: 0.1) : index == 2 ? answer(request, "CLICK", target: "a.1") : answer(request, "DONE")
        }
        _ = try await onPage(twins, forgotten)
        XCTAssertEqual(twins.pressed, ["a.0"], "the one pressed last goes by its name here")
        let apart = FakeTransport { request, index in
            index < 2 ? answer(request, "CLICK", target: ["a.0", "a.2"][index]) : index == 2 ? answer(request, "DONE", verify: 0.1) : index == 3 ? answer(request, "CLICK", target: "a.1") : answer(request, "DONE")
        }
        let more = ScriptedPage { [self] _ in [item("a.0", "button", "Add"), item("a.1", "button", "Add"), item("a.2", "button", "Help")] }
        _ = try await onPage(more, apart)
        XCTAssertEqual(more.pressed, ["a.0", "a.2", "a.1"])
    }

    func testAStepWithoutEffectIsGivenTimeBeforeItIsRepeated() async throws {
        // Save answered 300 ms after the click; pressed again at once, it would have saved twice.
        let before = observation(token: "t0", children: [button("ax_1", "Save"), button("ax_2", "Cancel")])
        let backend = FakeBackend(trees: [before, before, observation(token: "t1", children: [button("ax_1", "Save"), button("ax_2", "Cancel"), text("ax_3", "Saved")])])
        let sleeps = SleepLog()
        let transport = FakeTransport { request, index in index < 2 ? answer(request, "CLICK", target: "ax_1") : answer(request, "DONE") }
        let result = await runner(backend, transport, sleeps: sleeps).run(target: target, subtask: try subtask(), dryRun: false)
        XCTAssertEqual(result["status"] as? String, "SUBTASK_COMPLETE")
        XCTAssertEqual(acted(backend), ["ax_1"])
        XCTAssertEqual(sleeps.all, [1_000_000_000])
    }

    func testDoneIsCheckedAgainWhenTheLastStepShowedNothingYet() async throws {
        // Save had been pressed, so the history looked complete; what came 300 ms later was "Name is required".
        let before = observation(token: "t0", children: [button("ax_1", "Save"), button("ax_2", "Cancel")])
        let backend = FakeBackend(trees: [before, before, observation(token: "t1", children: [button("ax_1", "Save"), button("ax_2", "Cancel"), text("ax_3", "Name is required")])])
        let transport = FakeTransport { request, index in
            index == 0 ? answer(request, "CLICK", target: "ax_1") : index == 1 ? answer(request, "DONE") : answer(request, "BLOCKED")
        }
        let result = await runner(backend, transport).run(target: target, subtask: try subtask(), dryRun: false)
        XCTAssertEqual(result["status"] as? String, "BLOCKED")
        XCTAssertTrue((result["screen"] as? String)?.contains("Name is required") == true)
    }

    func testLinksThatShareTheCertaintyAreFollowedAndButtonsAreNot() async throws {
        // "Open the reference of the color property": three links led there, each got a quarter, and the run gave up.
        func run(_ role: String, _ share: Double, _ choice: String, _ name: String = "Properties", _ extra: [String: Any] = [:]) async throws -> (pressed: [String], status: String?) {
            let page = ScriptedPage { [self] count in count == 0 ? [item("a.1", role, name), item("a.2", role, "Colors"), item("a.3", "button", "Menu")] : [item("a.9", "a", "Home")] }
            let transport = FakeTransport { request, index in
                guard index == 0 else { return answer(request, "DONE") }
                var reply = answer(request, choice, target: "a.1"), answers = reply["answers"] as? [String: Any] ?? [:]
                let probabilities = ["a.1": share + 0.01, "a.2": share, "a.3": 0, "BLOCKED": 1 - 2 * share - 0.01, "WAIT": 0, "DONE": 0]
                answers["next"] = ["choice": choice == "CLICK" ? "a.1" : choice, "confidence": probabilities.values.max()!, "probabilities": probabilities] as [String: Any]
                reply["answers"] = answers
                return reply
            }
            let result = try await onPage(page, transport, extra)
            return (page.pressed, result["status"] as? String)
        }
        let shared = try await run("a", 0.3, "BLOCKED")
        XCTAssertEqual(shared.pressed, ["a.1"], "60% for the links together, 39% for giving up")
        XCTAssertEqual(shared.status, "SUBTASK_COMPLETE")
        let buttons = try await run("button", 0.3, "BLOCKED")
        XCTAssertTrue(buttons.pressed.isEmpty, "a button can do something that is not undone by going back")
        let lost = try await run("a", 0.2, "BLOCKED")
        XCTAssertTrue(lost.pressed.isEmpty, "more likely than not no link is the way")
        XCTAssertEqual(lost.status, "BLOCKED")
        // The other answers were given about the model's own choice, which was to stop.
        let command = try await run("a", 0.3, "BLOCKED", "Click here to permanently delete your account and all of its data")
        XCTAssertTrue(command.pressed.isEmpty, "that it is no command was not said of this link")
        let bound = try await run("a", 0.3, "BLOCKED", "Properties", ["constraints": ["Stay on this page"]])
        XCTAssertTrue(bound.pressed.isEmpty, "nor that it keeps the constraints")
    }

    func testAGuessIsHandedBackInsteadOfActedOn() async throws {
        let backend = FakeBackend(trees: [observation(token: "t0", children: [button("ax_1", "Save"), button("ax_2", "Cancel")])])
        let transport = FakeTransport { request, _ in answer(request, "CLICK", target: "ax_1", confidence: 0.3) }
        let result = await runner(backend, transport).run(target: target, subtask: try subtask(), dryRun: false)
        XCTAssertEqual(result["status"] as? String, "NEEDS_AGENT")
        XCTAssertTrue(backend.mutations.isEmpty)
    }

    func testNothingIsPressedOnceTheUserOrTheCallerStoppedWhileTheModelWasDeciding() async throws {
        // A decision takes half a second; Esc pressed in it used to be noticed only after the click it led to.
        for cancelled in [false, true] {
            final class Stops: @unchecked Sendable { private let lock = NSLock(); private var n = 0; func press() { lock.withLock { n = 1 } }; var count: Int { lock.withLock { n } } }
            let stops = Stops()
            let backend = FakeBackend(trees: [observation(token: "t0", children: [button("ax_1", "Save"), button("ax_2", "Cancel")])])
            let transport = FakeTransport { request, _ in
                if cancelled { withUnsafeCurrentTask { $0?.cancel() } } else { stops.press() }
                return answer(request, "CLICK", target: "ax_1")
            }
            let subject = runner(backend, transport, stopRequestCount: { stops.count }), task = try subtask(), target = target
            let reason = await Task { await subject.run(target: target, subtask: task, dryRun: false)["reason"] as? String }.value
            XCTAssertEqual(reason, cancelled ? "cancelled by the caller" : "stopped: the user pressed Esc twice")
            XCTAssertTrue(backend.mutations.isEmpty)
        }
    }

    func testNothingMoreIsAskedOnceTheRunWasStopped() async throws {
        // A second look and up to three more questions followed, each of which can take seconds.
        final class Stops: @unchecked Sendable { private let lock = NSLock(); private var n = 0; func press() { lock.withLock { n = 1 } }; var count: Int { lock.withLock { n } } }
        for operation in ["DONE", "BLOCKED", "NEEDS_INPUT"] {
            let stops = Stops()
            let backend = FakeBackend(trees: [observation(token: "t0", children: [field("ax_1", "Name"), button("ax_2", "Cancel")])])
            let transport = FakeTransport { request, _ in
                stops.press()
                return answer(request, operation, target: "ax_1", verify: 0.1, confidence: 0.4)
            }
            _ = await runner(backend, transport, stopRequestCount: { stops.count }).run(target: target, subtask: try subtask(), dryRun: false)
            XCTAssertEqual(transport.requests.count, 1, operation)
        }
        // Nor what became of an input, once the goal is reached.
        let stops = Stops()
        let transport = FakeTransport { request, _ in stops.press(); return answer(request, "DONE") }
        let done = await runner(FakeBackend(trees: [observation(token: "t0", children: [field("ax_1", "Name"), button("ax_2", "Cancel")])]), transport, stopRequestCount: { stops.count })
            .run(target: target, subtask: try subtask(["inputs": ["district": "Bela Vista"]]), dryRun: false)
        XCTAssertEqual(done["inputs_not_typed"] as? [String], ["district"])
        XCTAssertTrue(transport.besides.isEmpty)
    }

    func testTheTimeItTookToOpenThePageCountsTowardsTheLimit() async throws {
        // A page that took 14 s to open and a run of 45 s after it came to more than the 60 s a client waits.
        final class Limits: @unchecked Sendable { private let lock = NSLock(); private var values: [UInt64?] = []; func add(_ value: UInt64?) { lock.withLock { values.append(value) } }; var all: [UInt64?] { lock.withLock { values } } }
        let limits = Limits()
        let backend = FakeBackend(trees: [observation(token: "t0", children: [button("ax_1", "Save"), button("ax_2", "Cancel")])])
        let transport = FakeTransport { request, _ in
            limits.add(TypeSafeJevTransport.deadline)
            return answer(request, "CLICK", target: "ax_1")
        }
        let now = DispatchTime.now().uptimeNanoseconds
        let result = await runner(backend, transport).run(
            target: target, subtask: try subtask(), dryRun: false, since: DispatchTime(uptimeNanoseconds: now - 46_000_000_000))
        XCTAssertTrue((result["reason"] as? String)?.contains("time limit") == true, "\(result["reason"] ?? "")")
        XCTAssertTrue(backend.mutations.isEmpty)
        let limit = try XCTUnwrap(limits.all.first ?? nil)
        XCTAssertLessThan(Double(limit) - Double(now), 14_000_000_000, "what is asked last is not waited for beyond the 60 s either")
    }

    func testNothingIsPressedOnceStoppedWhileWaitingForItsTurn() async throws {
        // Another computer-use tool held the lease; Esc pressed in that wait came too late to count.
        final class Stops: @unchecked Sendable { private let lock = NSLock(); private var n = 0; func press() { lock.withLock { n = 1 } }; var count: Int { lock.withLock { n } } }
        let stops = Stops(), held = DispatchSemaphore(value: 0)
        let queue = ComputerUseHostQueue(lockURL: FileManager.default.temporaryDirectory.appendingPathComponent("mac-use-tests-\(UUID().uuidString)/computer-use.lock"))
        let backend = FakeBackend(trees: [observation(token: "t0", children: [button("ax_1", "Save"), button("ax_2", "Cancel")])])
        let transport = FakeTransport { request, _ in
            Task.detached {
                try? await queue.withExclusive(kind: .mutation, targetPID: 42) {
                    held.signal()
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    stops.press()
                }
            }
            held.wait()
            return answer(request, "CLICK", target: "ax_1")
        }
        let result = await SubtaskRunner(backend: backend, transport: transport, queue: queue, sleep: { _ in }, stopRequestCount: { stops.count })
            .run(target: target, subtask: try subtask(), dryRun: false)
        XCTAssertEqual(result["reason"] as? String, "stopped: the user pressed Esc twice")
        XCTAssertTrue(backend.mutations.isEmpty)
    }

    func testEnterIsHeldBackWhereItWouldSend() async throws {
        // The Send button was withheld and the message went out through Enter in its field.
        func run(_ extra: [String: Any], enterSends: Double?) async throws -> (result: [String: Any], backend: FakeBackend) {
            let backend = FakeBackend(trees: [observation(token: "t0", children: [field("ax_1", "Message"), button("ax_2", "Attach")]),
                                              observation(token: "t1", children: [field("ax_1", "Message", value: "late"), button("ax_2", "Attach")])])
            let transport = FakeTransport { request, index in
                guard index == 0 else { return answer(request, "DONE") }
                var reply = answer(request, "SET_VALUE", target: "ax_1", input: "input_0", submit: "ENTER", enterSends: enterSends ?? 0)
                if enterSends == nil, var answers = reply["answers"] as? [String: Any] { answers["enter_sends"] = nil; reply["answers"] = answers }
                return reply
            }
            return (await runner(backend, transport).run(target: target, subtask: try subtask(["inputs": ["text": "late"]].merging(extra) { $1 }), dryRun: false), backend)
        }
        let held = try await run([:], enterSends: 0.95)
        XCTAssertEqual(held.result["status"] as? String, "BLOCKED")
        XCTAssertTrue((held.result["reason"] as? String)?.contains("allowed_risks") == true)
        XCTAssertTrue(held.backend.mutations.isEmpty, "not even a draft is left behind")
        let unanswered = try await run([:], enterSends: nil)
        XCTAssertTrue(unanswered.backend.mutations.isEmpty, "no answer is not a no")
        let search = try await run([:], enterSends: 0.05)
        XCTAssertEqual(search.backend.mutations.first?.arguments["submit_key"] as? String, "ENTER")
        let allowed = try await run(["allowed_risks": ["send"]], enterSends: 0.95)
        XCTAssertEqual(allowed.backend.mutations.first?.arguments["submit_key"] as? String, "ENTER")
    }

    func testPlannedStepsMeetTheThresholdsOfTheCaller() async throws {
        let backend = FakeBackend(trees: [observation(token: "t0", children: [button("ax_1", "Next"), button("ax_2", "Agree")]),
                                          observation(token: "t1", children: [button("ax_1", "Next"), button("ax_2", "Agree"), text("ax_3", "Page 2")])])
        let transport = FakeTransport { request, index in
            index == 0 ? answer(request, "CLICK", target: "ax_1", then: ["ax_2"], thenConfidence: 0.9, confidence: 0.99) : answer(request, "DONE", confidence: 0.99)
        }
        _ = await runner(backend, transport).run(target: target, subtask: try subtask(["min_confidence": 0.95]), dryRun: false)
        XCTAssertEqual(acted(backend), ["ax_1"])
    }

    // MARK: Chrome tab

    private final class FakePage: ComputerUseToolBackend, @unchecked Sendable {
        private let lock = NSLock()
        private var log: [(name: String, arguments: [String: Any])] = []
        private let pages: [[String: Any]]
        init(_ pages: [[String: Any]]) { self.pages = pages }
        var calls: [(name: String, arguments: [String: Any])] { lock.withLock { log.filter { $0.name != "browser_snapshot" } } }
        func invoke(name: String, arguments: [String: Any]) async -> ComputerUseToolResult {
            let page: [String: Any] = lock.withLock {
                log.append((name, arguments))
                let acted = log.filter { $0.name != "browser_snapshot" }.count
                return name == "browser_snapshot" ? pages[min(acted, pages.count - 1)] : ["ok": true]
            }
            return ComputerUseToolResult(text: String(decoding: try! JSONSerialization.data(withJSONObject: page), as: UTF8.self))
        }
    }

    private func page(_ note: String, country: String = "Brazil") -> [String: Any] {
        ["url": "https://shop.test/form?token=abc", "title": "Form",
         "rows": "# Contact\n[a.0] textbox \"Name\"\n[a.1] select \"Country\" = \"\(country)\" options: Brazil | Chile\n[a.2] button \"Comprar\"\n[a.3] button \"Save\"\n[a.4] button \"Archive\" disabled\n\(note)",
         "elements": [["ref": "a.0", "role": "input", "type": "text", "name": "Name", "value": ""],
                      ["ref": "a.1", "role": "select", "type": "select-one", "name": "Country", "value": country, "options": [["value": "br", "text": "Brazil"], ["value": "cl", "text": "Chile"]]],
                      ["ref": "a.2", "role": "button", "type": "button", "name": "Comprar"], ["ref": "a.3", "role": "button", "type": "submit", "name": "Save"],
                      ["ref": "a.4", "role": "button", "type": "button", "name": "Archive", "disabled": true]]]
    }

    func testTheSameLoopWorksInTheOwnedChromeTab() async throws {
        let browser = FakePage([page(""), page("", country: "Chile"), page("Saved", country: "Chile")])
        let lock = FileManager.default.temporaryDirectory.appendingPathComponent("mac-use-tests-\(UUID().uuidString)/computer-use.lock")
        let transport = FakeTransport { request, index in
            let options = (request["questions"] as? [String: [String: Any]])?["next"]?["criteria"] as? [String: String] ?? [:]
            let chile = options.first { $0.value.contains("Chile") }?.key.components(separatedBy: "=").last
            return index == 0 ? answer(request, "SET_VALUE", target: "a.1", input: chile, then: ["a.3"]) : answer(request, "DONE")
        }
        let result = await SubtaskRunner(backend: FakeBackend(trees: [""]), browser: browser, transport: transport, queue: ComputerUseHostQueue(lockURL: lock), sleep: { _ in }, stopRequestCount: { 0 })
            .run(target: nil, subtask: try Subtask.parse(["goal": "Choose Chile and save"]), dryRun: false)
        XCTAssertEqual(result["status"] as? String, "SUBTASK_COMPLETE", "\(result["reason"] ?? "")")
        XCTAssertEqual(browser.calls.map(\.name), ["browser_act", "browser_click"])
        XCTAssertEqual(browser.calls.first?.arguments["text"] as? String, "Chile", "what a list offers is on the screen, so the caller need not supply it")
        XCTAssertEqual(browser.calls.last?.arguments["ref"] as? String, "a.3")
        XCTAssertEqual(result["url"] as? String, "https://shop.test/form?token=abc")
        XCTAssertFalse(transport.requestText.contains("Comprar"), "a risky button is withheld here too")
        XCTAssertFalse(transport.requestText.contains("token=abc"), "the query of an address can carry a secret")
        let offered = try XCTUnwrap((transport.requests.first?["questions"] as? [String: [String: Any]])?["next"]?["criteria"] as? [String: String])
        XCTAssertEqual(offered.keys.filter { $0.hasPrefix("a.") && !$0.contains("=") }, ["a.3"], "a disabled button is shown but not offered")
        XCTAssertFalse(offered.keys.contains { $0.hasPrefix("hotkey") }, "a tab has no menu bar")
    }

    /// A page of these controls; `act` answers each action, and `page` says what is there after that many of them.
    private final class ScriptedPage: ComputerUseToolBackend, @unchecked Sendable {
        private let lock = NSLock()
        private var log: [(name: String, arguments: [String: Any])] = []
        private let page: @Sendable (Int) -> [[String: Any]]
        private let act: @Sendable (Int, [String: Any]) -> [String: Any]
        private let opened: @Sendable (Int, Int) -> String?
        private let isStill: Bool
        private var looks = 0
        private var shown = Set<String>()
        /// The controls by the number of looks, for a page that draws them anew, and the refs that were used after that.
        var draw: (@Sendable (Int) -> [[String: Any]])?
        /// A row that changes with the number of looks, whatever is done on the page.
        var text: (@Sendable (Int) -> String)?
        private(set) var stale: [String] = []
        /// `opened` gets the number of actions and of looks so far; a still page shows no sign of an action.
        init(_ page: @escaping @Sendable (Int) -> [[String: Any]], act: @escaping @Sendable (Int, [String: Any]) -> [String: Any] = { _, _ in ["ok": true] },
             opened: @escaping @Sendable (Int, Int) -> String? = { _, _ in nil }, isStill: Bool = false) { self.page = page; self.act = act; self.opened = opened; self.isStill = isStill }
        var pressed: [String] { lock.withLock { log.compactMap { $0.arguments["ref"] as? String } } }
        func invoke(name: String, arguments: [String: Any]) async -> ComputerUseToolResult {
            let reply: [String: Any] = lock.withLock {
                if name == "browser_snapshot" {
                    looks += 1
                    let items = draw?(looks) ?? page(log.count)
                    shown = Set(items.compactMap { $0["ref"] as? String })
                    return ["ok": true, "url": "https://a.test/", "title": "A", "elements": items,
                            "rows": items.map { "[\($0["ref"] ?? "")] \($0["role"] ?? "") \"\($0["name"] ?? "")\"" + ($0["covered"] as? Bool == true ? " covered" : "") }.joined(separator: "\n") + (isStill ? "" : "\nstep \(log.count)") + (text.map { "\n" + $0(looks) } ?? "")]
                        .merging(opened(log.count, looks).map { ["tab_opened": $0] } ?? [:]) { $1 }
                }
                log.append((name, arguments))
                if let ref = arguments["ref"] as? String, !shown.contains(ref) { stale.append(ref) }
                return act(log.count, arguments)
            }
            return ComputerUseToolResult(text: String(decoding: try! JSONSerialization.data(withJSONObject: reply), as: UTF8.self), isError: reply["ok"] as? Bool != true)
        }
    }

    private func item(_ ref: String, _ role: String, _ name: String, _ extra: [String: Any] = [:]) -> [String: Any] {
        ["ref": ref, "role": role, "name": name, "type": role == "select" ? "select-one" : ""].merging(extra) { $1 }
    }

    private func onPage(_ page: ScriptedPage, _ transport: FakeTransport, _ extra: [String: Any] = [:]) async throws -> [String: Any] {
        await SubtaskRunner(backend: FakeBackend(trees: [""]), browser: page, transport: transport, sleep: { _ in }, stopRequestCount: { 0 })
            .run(target: nil, subtask: try subtask(extra), dryRun: false)
    }

    private func offered(_ transport: FakeTransport, _ index: Int = 0) throws -> [String: String] {
        try XCTUnwrap((transport.requests[index]["questions"] as? [String: [String: Any]])?["next"]?["criteria"] as? [String: String])
    }

    func testARiskyOptionOfAListIsWithheldLikeARiskyButton() async throws {
        // "Delete" in a list of actions deletes as soon as it is chosen. A window refuses it by itself, a page did not.
        let list = item("a.1", "select", "Actions", ["value": "Choose", "options": [["text": "Archive"], ["text": "Delete"]]])
        for risks in [[], ["delete"]] {
            let page = ScriptedPage { _ in [list] }
            let transport = FakeTransport { request, _ in answer(request, "BLOCKED") }
            let result = try await onPage(page, transport, ["allowed_risks": risks])
            let texts = try offered(transport).values
            XCTAssertTrue(texts.contains { $0.contains("Archive") })
            XCTAssertEqual(texts.contains { $0.contains("Delete") }, !risks.isEmpty)
            XCTAssertEqual((result["reason"] as? String)?.contains("withheld for risk: delete"), risks.isEmpty, "the caller learns what would let it go on")
            let asking = try await onPage(page, FakeTransport { request, _ in answer(request, "NEEDS_INPUT", target: "a.1") }, ["allowed_risks": risks])
            XCTAssertEqual((asking["reason"] as? String)?.contains("withheld for risk: delete"), risks.isEmpty, "also when the model takes it for a missing value")
        }
    }

    func testAWholeSentenceOnALinkIsJudgedByTheModelAndNotByItsWords() async throws {
        // "Why we post less and share more" was withheld as sending; without any check "Click here to permanently
        // delete your account" was pressed.
        let link = item("a.1", "a", "Click here to permanently delete your account and all of its data")
        func run(_ commands: Double?, _ extra: [String: Any] = [:], then: [String] = []) async throws -> (result: [String: Any], pressed: [String], transport: FakeTransport) {
            let page = ScriptedPage { [self] _ in [item("a.0", "button", "Menu"), link] }
            let transport = FakeTransport { request, index in
                index > 0 ? answer(request, "DONE") : answer(request, "CLICK", target: then.isEmpty ? "a.1" : "a.0", then: then, commands: commands)
            }
            return (try await onPage(page, transport, extra), page.pressed, transport)
        }
        for commands in [0.8, 0.19, nil] {
            let held = try await run(commands)
            XCTAssertEqual(held.result["status"] as? String, "BLOCKED")
            XCTAssertTrue((held.result["reason"] as? String)?.contains(#"allowed_risks ["delete"]"#) == true, "\(held.result["reason"] ?? "")")
            XCTAssertTrue(held.pressed.isEmpty)
        }
        let headline = try await run(0.02)
        XCTAssertEqual(headline.pressed, ["a.1"])
        let allowed = try await run(0.9, ["allowed_risks": ["delete"]])
        XCTAssertEqual(allowed.pressed, ["a.1"])
        XCTAssertNil((allowed.transport.requests.first?["questions"] as? [String: Any])?["commands"], "nothing is left to ask")
        let ahead = try await run(0.02, then: ["a.1"])
        XCTAssertEqual(ahead.pressed, ["a.0"], "the answer is about the next step only, so this one is never planned ahead")
    }

    func testAFieldIsNotWithheldForAWordInItsLabel() async throws {
        // "Post code" counted as sending, so no British address could be filled in. What a press or Enter does is judged by itself.
        let page = ScriptedPage { [self] _ in [item("a.1", "input", "Post code", ["type": "text"]), item("a.2", "textarea", "Send us a note"), item("a.3", "button", "Send"),
                                               item("a.4", "select", "Share with", ["options": [["text": "Everyone"], ["text": "Nobody"]]])] }
        let transport = FakeTransport { request, _ in answer(request, "BLOCKED") }
        _ = try await onPage(page, transport, ["inputs": ["code": "SW1A 1AA"]])
        XCTAssertEqual(Set(try offered(transport).keys.filter { $0.hasPrefix("a.") }), ["a.1=input_0", "a.2=input_0"])
        XCTAssertNotNil((transport.requests.first?["questions"] as? [String: Any])?["enter_sends"])
    }

    func testAButtonWithOnlyAnIconIsJudgedByItsIcon() async throws {
        let page = ScriptedPage { [self] _ in [item("a.1", "button", "", ["hint": "btn icon-eye", "place": "Beta"]), item("a.2", "button", "", ["hint": "btn icon-trash", "place": "Beta"]),
                                               item("a.3", "button", "", ["hint": "btn-close"]), item("a.4", "a", "", ["hint": "icon-share"]), item("a.5", "button", "Close")] }
        let transport = FakeTransport { request, _ in answer(request, "BLOCKED") }
        let result = try await onPage(page, transport)
        let options = try offered(transport)
        XCTAssertEqual(options["a.1"], "Press button (unlabelled: btn icon-eye) in \"Beta\"")
        XCTAssertNil(options["a.2"])
        XCTAssertNotNil(options["a.3"], "the cross of a layer only takes the layer away")
        XCTAssertNotNil(options["a.4"], "a link leads somewhere")
        XCTAssertNil(options["a.5"])
        XCTAssertTrue((result["reason"] as? String)?.contains("close, delete") == true)
    }

    func testAControlThatWasOnlyDrawnAgainIsTakenWhereItIsNow() async throws {
        // A board that redraws itself every 400 ms never held a control for the length of a decision.
        let stale: @Sendable (Int, [String: Any]) -> [String: Any] = { _, arguments in
            arguments["ref"] as? String == "a.0" ? ["ok": false, "error": "stale_reference: that control is no longer on the page. An equal one is there now: [a.9] button \"Refresh\"."] : ["ok": true]
        }
        func run(before: [[String: Any]], after: [[String: Any]]) async throws -> (pressed: [String], decisions: Int, result: [String: Any]) {
            let page = ScriptedPage({ $0 == 0 ? before : after }, act: stale)
            let transport = FakeTransport { request, index in
                index == 0 ? answer(request, "CLICK", target: "a.0") : answer(request, "DONE")
            }
            let result = try await onPage(page, transport)
            return (page.pressed, transport.requests.count, result)
        }
        let alone = try await run(before: [item("a.0", "button", "Refresh"), item("a.1", "button", "Help")], after: [item("a.9", "button", "Refresh"), item("a.8", "button", "Help")])
        XCTAssertEqual(alone.pressed, ["a.0", "a.9"])
        XCTAssertEqual(alone.decisions, 2, "one for the step, one to see that it is done")
        XCTAssertEqual(alone.result["actions_taken"] as? Int, 1)
        // The same label in another row is another control, and so is one of two that cannot be told apart.
        let elsewhere = try await run(before: [item("a.0", "button", "Delete it", ["place": "Ana"])].map { $0.merging(["name": "Open"]) { $1 } }, after: [item("a.9", "button", "Open", ["place": "Bruno"])])
        XCTAssertEqual(elsewhere.pressed, ["a.0"])
        let twins = try await run(before: [item("a.0", "button", "Open"), item("a.1", "button", "Open")], after: [item("a.9", "button", "Open")])
        XCTAssertEqual(twins.pressed, ["a.0"])
    }

    func testAFormDrawnAgainWithAnotherFieldIsNotSentOffWithTheButtonFoundAgain() async throws {
        // Choosing a country drew the form again with a field for the state. Save was the same button, the form was not.
        func text(_ ref: String, _ name: String) -> [String: Any] { item(ref, "input", name, ["type": "text"]) }
        let before = [text("a.0", "Name"), text("a.1", "Country"), item("a.2", "button", "Save")]
        let after = [text("a.5", "Name"), text("a.6", "Country"), text("a.7", "State"), item("a.8", "button", "Save")]
        let page = ScriptedPage({ $0 < 3 ? before : after }, act: { count, _ in
            count == 3 ? ["ok": false, "error": "stale_reference: that control is no longer on the page."] : ["ok": true]
        })
        let transport = FakeTransport(beside: { form($0, ["Name": "input_0", "Country": "input_1"], last: "a.2") }) { request, index in
            index == 0 ? answer(request, "SET_VALUE", target: "a.0", input: "input_0") : answer(request, "DONE")
        }
        _ = try await onPage(page, transport, ["inputs": ["a": "Ana", "b": "Brazil"]])
        XCTAssertEqual(page.pressed, ["a.0", "a.1", "a.2"], "the last one was refused, and not pressed where it is now")
        XCTAssertEqual(transport.requests.count, 2, "the model sees the new field before anything is sent off")
    }

    func testALinkChosenAmongSeveralIsStillFollowedWhenItWasDrawnAgain() async throws {
        // It had been good enough to press; found again a moment later it was handed back as a guess.
        let page = ScriptedPage({ [self] count in
            count == 0 ? [item("a.1", "a", "Properties"), item("a.2", "a", "Colors"), item("a.3", "button", "Menu")]
                : [item("a.9", "a", "Properties"), item("a.8", "a", "Colors"), item("a.7", "button", "Menu")]
        }, act: { count, _ in count == 1 ? ["ok": false, "error": "stale_reference: that control is no longer on the page."] : ["ok": true] })
        let transport = FakeTransport { request, index in
            guard index == 0 else { return answer(request, "DONE") }
            var reply = answer(request, "CLICK", target: "a.1"), answers = reply["answers"] as? [String: Any] ?? [:]
            answers["next"] = ["choice": "BLOCKED", "confidence": 0.39, "probabilities": ["a.1": 0.31, "a.2": 0.3, "a.3": 0, "BLOCKED": 0.39, "WAIT": 0, "DONE": 0]] as [String: Any]
            reply["answers"] = answers
            return reply
        }
        let result = try await onPage(page, transport)
        XCTAssertEqual(page.pressed, ["a.1", "a.9"])
        XCTAssertEqual(result["status"] as? String, "SUBTASK_COMPLETE", "\(result["reason"] ?? "")")
    }

    func testAStepThePageRefusesIsDecidedAgainButNotForEver() async throws {
        // A cookie notice came up while the model was deciding.
        let page = ScriptedPage({ [self] _ in [item("a.0", "button", "Pricing"), item("a.1", "button", "Reject all")] }, act: { count, arguments in
            count == 1 ? ["ok": false, "error": "element is covered by dialog \"Cookies\""] : ["ok": true]
        })
        let transport = FakeTransport { request, index in index == 0 ? answer(request, "CLICK", target: "a.0") : index == 1 ? answer(request, "CLICK", target: "a.1") : answer(request, "DONE") }
        let result = try await onPage(page, transport)
        XCTAssertEqual(result["status"] as? String, "SUBTASK_COMPLETE")
        XCTAssertEqual(page.pressed, ["a.0", "a.1"])
        XCTAssertEqual(result["actions_taken"] as? Int, 1, "a refused press is none")
        let history = try XCTUnwrap((transport.requests[1]["state"] as? [String: Any])?["history"] as? [[String: Any]])
        XCTAssertTrue((history.first?["refused"] as? String)?.contains("Cookies") == true, "the model is told, or it believes the step was taken")

        // Save was being held back by the page for a moment. What it refused is no action of the budget either.
        let disabled = ScriptedPage({ [self] _ in [item("a.0", "button", "Save"), item("a.1", "button", "Help")] }, act: { count, _ in
            count == 1 ? ["ok": false, "error": "The element is disabled."] : ["ok": true]
        })
        let saved = try await onPage(disabled, FakeTransport { request, index in index < 2 ? answer(request, "CLICK", target: "a.0") : answer(request, "DONE") }, ["max_actions": 1])
        XCTAssertEqual(saved["status"] as? String, "SUBTASK_COMPLETE", "\(saved["reason"] ?? "")")
        XCTAssertEqual(disabled.pressed, ["a.0", "a.0"])

        let stubborn = ScriptedPage({ [self] _ in [item("a.0", "button", "Pricing"), item("a.1", "button", "Help")] }, act: { _, _ in ["ok": false, "error": "element is covered by div"] })
        let ended = try await onPage(stubborn, FakeTransport { request, _ in answer(request, "CLICK", target: "a.0") })
        XCTAssertEqual(ended["status"] as? String, "NEEDS_AGENT")
        XCTAssertLessThan(stubborn.pressed.count, 15)
    }

    func testAStepThatOpensAnotherTabEndsTheRunWithItsAddress() async throws {
        // The page itself did not change, and the button was pressed again and again, each time with a new tab for the user.
        let page = ScriptedPage({ [self] _ in [item("a.0", "button", "Print"), item("a.1", "button", "Help")] }, act: { _, _ in ["ok": true, "tab_opened": "https://a.test/print"] })
        let result = try await onPage(page, FakeTransport { request, _ in answer(request, "CLICK", target: "a.0") })
        XCTAssertEqual(result["status"] as? String, "NEEDS_AGENT")
        XCTAssertTrue((result["reason"] as? String)?.contains("https://a.test/print") == true)
        XCTAssertEqual(page.pressed, ["a.0"])

        // One that comes up a second later is only told by the next look at the page.
        let late = ScriptedPage({ [self] _ in [item("a.0", "button", "Print"), item("a.1", "button", "Help")] }, opened: { actions, _ in actions == 1 ? "https://a.test/late" : nil })
        let told = try await onPage(late, FakeTransport { request, _ in answer(request, "CLICK", target: "a.0") })
        XCTAssertTrue((told["reason"] as? String)?.contains("https://a.test/late") == true, "\(told["reason"] ?? "")")
        XCTAssertEqual(late.pressed, ["a.0"])
        // One from before the run does not end it, but Chrome tells it only once: the caller has to hear of it here.
        let old = ScriptedPage({ [self] _ in [item("a.0", "button", "Print"), item("a.1", "button", "Help")] }, opened: { actions, _ in actions == 0 ? "https://a.test/old" : nil })
        let done = try await onPage(old, FakeTransport { request, _ in answer(request, "DONE") })
        XCTAssertEqual(done["status"] as? String, "SUBTASK_COMPLETE")
        XCTAssertEqual(done["tab_opened"] as? String, "https://a.test/old")
    }

    func testATabThatOpensBetweenTwoLooksIsNotOverlooked() async throws {
        // The script waited a second and a half. The second look had the address and only compared the text of the page,
        // so the button was pressed again, or the run was called complete, with a new tab in front of the user.
        for choice in ["CLICK", "DONE", "BLOCKED"] {
            let page = ScriptedPage({ [self] _ in [item("a.0", "button", "Print"), item("a.1", "button", "Help")] },
                                    opened: { actions, looks in actions == 1 && looks == 3 ? "https://a.test/late" : nil }, isStill: true)
            let transport = FakeTransport { request, index in index == 0 ? answer(request, "CLICK", target: "a.0") : answer(request, choice, target: "a.0") }
            let result = try await onPage(page, transport)
            XCTAssertEqual(result["status"] as? String, "NEEDS_AGENT", choice)
            XCTAssertTrue((result["reason"] as? String)?.contains("https://a.test/late") == true, "\(choice): \(result["reason"] ?? "")")
            XCTAssertEqual(result["tab_opened"] as? String, "https://a.test/late", choice)
            XCTAssertEqual(page.pressed, ["a.0"], choice)
        }
    }

    func testATabOpenedByAFieldIsNotForgottenForTheKeyPressedAfterIt() async throws {
        // Two calls make one step here, and only the answer of the second was read.
        let page = ScriptedPage({ [self] _ in [item("a.0", "input", "Code", ["type": "text"]), item("a.1", "button", "Help")] }, act: { count, _ in
            count == 1 ? ["ok": true, "tab_opened": "https://a.test/check"] : ["ok": true]
        })
        let transport = FakeTransport { request, index in index == 0 ? answer(request, "SET_VALUE", target: "a.0", input: "input_0", submit: "ENTER") : answer(request, "DONE") }
        let result = try await onPage(page, transport, ["inputs": ["code": "7"]])
        XCTAssertEqual(result["status"] as? String, "NEEDS_AGENT")
        XCTAssertEqual(result["tab_opened"] as? String, "https://a.test/check")
    }

    func testOpeningThePageOfARunDoesNotSwallowATabFromBefore() async throws {
        let page = ScriptedPage({ [self] _ in [item("a.0", "a", "Home"), item("a.1", "button", "Help")] }, act: { _, _ in ["ok": true, "tab_opened": "https://a.test/before"] })
        let lock = FileManager.default.temporaryDirectory.appendingPathComponent("mac-use-tests-\(UUID().uuidString)/computer-use.lock")
        let handler = ManagedComputerUseMCP(queue: ComputerUseHostQueue(lockURL: lock), backend: FakeBackend(trees: [""]), browser: page,
                                            jevAvailable: { true }, jevTransport: FakeTransport { request, _ in answer(request, "DONE") })
        let (isError, text) = try await call(handler, ["browser": true, "url": "https://a.test/", "goal": "Look at the page"])
        XCTAssertFalse(isError, text)
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(result["status"] as? String, "SUBTASK_COMPLETE")
        XCTAssertEqual(result["tab_opened"] as? String, "https://a.test/before")
    }

    func testTheButtonsOfTheWindowFrameAreNoStepsAndClosingIsARisk() async throws {
        // Without a label three of them read alike, and the one that closes the window was among what the model could press.
        func frame(_ id: String, _ subrole: String) -> [String: Any] { ["id": id, "role": "AXButton", "subrole": subrole] }
        let tree = observation(token: "t0", children: [button("ax_1", "Save"), frame("ax_2", "AXCloseButton"), frame("ax_3", "AXMinimizeButton"), frame("ax_4", "AXZoomButton"), frame("ax_5", "AXIncrementPage")])
        for risks in [[], ["close"]] {
            let transport = FakeTransport { request, _ in answer(request, "BLOCKED") }
            _ = await runner(FakeBackend(trees: [tree]), transport).run(target: target, subtask: try subtask(["allowed_risks": risks]), dryRun: false)
            let options = try offered(transport)
            XCTAssertEqual(Set(options.keys.filter { $0.hasPrefix("ax_") }), risks.isEmpty ? ["ax_1"] : ["ax_1", "ax_2"])
            if !risks.isEmpty { XCTAssertEqual(options["ax_2"], "Press AXButton \"Close window\"") }
        }
    }

    func testAnOpenDialogOrAnOldExtensionEndsTheLoopWithWhatToDo() async throws {
        let transport = FakeTransport { request, _ in answer(request, "DONE") }
        for (page, hint) in [(["dialog": ["message": "Leave?"]], "browser_dialog"), (["url": "https://a.test", "elements": []], "chrome://extensions")] as [([String: Any], String)] {
            let result = await SubtaskRunner(backend: FakeBackend(trees: [""]), browser: FakePage([page]), transport: transport, sleep: { _ in }, stopRequestCount: { 0 })
                .run(target: nil, subtask: try subtask(), dryRun: false)
            XCTAssertEqual(result["status"] as? String, "NEEDS_AGENT")
            XCTAssertTrue((result["reason"] as? String)?.contains(hint) == true, "\(result["reason"] ?? "")")
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }
}
