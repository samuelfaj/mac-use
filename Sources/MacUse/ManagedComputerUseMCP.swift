import AppKit
import Foundation

public struct ComputerUseContentPart: Sendable, Equatable {
    public var type: String
    public var text: String?
    public var data: String?
    public var mimeType: String?

    public init(type: String, text: String? = nil, data: String? = nil, mimeType: String? = nil) {
        self.type = type
        self.text = text
        self.data = data
        self.mimeType = mimeType
    }

    public static func text(_ value: String) -> ComputerUseContentPart {
        ComputerUseContentPart(type: "text", text: value)
    }

    public static func image(data: String, mimeType: String) -> ComputerUseContentPart {
        ComputerUseContentPart(type: "image", data: data, mimeType: mimeType)
    }

    /// Decode one zavora / MCP content item. Image parts keep data + mimeType.
    public static func parse(_ object: [String: Any]) -> ComputerUseContentPart? {
        guard let type = object["type"] as? String, !type.isEmpty else { return nil }
        return ComputerUseContentPart(
            type: type,
            text: object["text"] as? String,
            data: object["data"] as? String,
            mimeType: object["mimeType"] as? String
        )
    }

    public func jsonObject() -> [String: Any] {
        var object: [String: Any] = ["type": type]
        if let text { object["text"] = text }
        if let data { object["data"] = data }
        if let mimeType { object["mimeType"] = mimeType }
        return object
    }
}

public struct ComputerUseToolResult: Sendable, Equatable {
    public var content: [ComputerUseContentPart]
    public var isError: Bool

    public init(content: [ComputerUseContentPart], isError: Bool = false) {
        self.content = content
        self.isError = isError
    }

    public init(text: String, isError: Bool = false) {
        self.content = [.text(text)]
        self.isError = isError
    }

    /// Decode an injected/backend tools/call result so screenshot/zoom images survive.
    public static func parseUpstream(_ object: [String: Any]) -> ComputerUseToolResult {
        if let error = object["error"] as? [String: Any] {
            let message = (error["message"] as? String) ?? String(describing: error)
            return ComputerUseToolResult(text: message, isError: true)
        }
        let result = object["result"] as? [String: Any] ?? object
        let raw = result["content"] as? [[String: Any]] ?? []
        let parts = raw.compactMap(ComputerUseContentPart.parse)
        return ComputerUseToolResult(
            content: parts,
            isError: result["isError"] as? Bool ?? false
        )
    }

    public func jsonContent() -> [[String: Any]] {
        content.map { $0.jsonObject() }
    }
}

public protocol ComputerUseToolBackend: Sendable {
    func invoke(name: String, arguments: [String: Any]) async -> ComputerUseToolResult
}

/// Test backend: records that the host queue admitted the call. Production uses
/// the shipped native backend; callers can inject another backend for tests.
public struct ComputerUseQueuedPassthroughBackend: ComputerUseToolBackend {
    public init() {}

    public func invoke(name: String, arguments: [String: Any]) async -> ComputerUseToolResult {
        let keys = arguments.keys.sorted().joined(separator: ",")
        return ComputerUseToolResult(
            text: "queued \(name)\(keys.isEmpty ? "" : " keys=\(keys)")",
            isError: false
        )
    }
}

/// MCP request handler for the shipped native host backend: screenshot plus
/// targeted semantic/input operations. Mutating and observation tools share
/// `ComputerUseHostQueue` so two bots never interleave HID.
public struct ManagedComputerUseMCP: Sendable {
    public static let serverName = ComputerUseHostQueue.serverName
    public static let screenshotTool = "screenshot"
    public static let leftClickTool = "left_click"
    public static let typeTool = "type"

    public static let observationTools: [String] = [
        screenshotTool,
        "zoom",
        "cursor_position",
        "list_windows",
        "get_ui_tree",
        "wait_for",
        "jev_decide",
        "run_subtask",
        "doctor",
        "cua_status",
    ]

    public static let mutationTools: [String] = [
        leftClickTool,
        typeTool,
        "click_element",
        "set_value",
        "menu_shortcut",
        "restore_window",
        "right_click",
        "mouse_move",
        "scroll",
        "key",
    ]

    /// cua-driver parity tools served by separate backends.
    static let desktopTools = DesktopToolsBackend.observationTools + DesktopToolsBackend.mutationTools
    static let inputTools = InputToolsBackend.observationTools + InputToolsBackend.mutationTools
    static let sessionTools = SessionToolsBackend.observationTools + SessionToolsBackend.mutationTools
    static let recordedTools = Set(mutationTools + DesktopToolsBackend.mutationTools + InputToolsBackend.mutationTools
        + ChromeProfileComputerUseBackend.mutationTools)

    /// The order of work in a few lines, the fastest way first: some clients cut the end off. The skill carries the detail.
    static let instructions = [
        "mac-use drives macOS windows and Chrome tabs. Read the mac-use skill (skills/mac-use/SKILL.md) for the full rules.",
        "1. For two or more clicks or fields, call run_subtask first: {goal, browser: true, url} for a page, {goal, target_app} for a window. A decision model does about one step per second, checks the result and returns the final screen; that is several times faster than deciding each step yourself. Put text to type in double quotes in the goal or in inputs, and pass allowed_risks when the user authorized a delete, send, purchase or close. When it stops, go on by hand from its screen.",
        "2. Pages by hand: browser_open returns the page when it is ready, as rows: [ref] role \"name\". browser_click, browser_type and browser_act take the ref and answer with the rows that changed, so do not read the page again. query narrows any of them. browser_status is for when Chrome does not answer.",
        "3. Windows by hand: get_ui_tree with target_app and a query gives - [ax_n] role \"title\". Act with element_id; click_element and set_value also take the state token of your latest result. An id keeps meaning the same element. Answers carry changes, or a screenshot when you work with x,y pixels.",
        "4. Never sleep: wait_for returns as soon as a text shows or goes, the screen is still, or plain-language criteria hold. run_steps sends several known calls at once.",
        "5. effect is ui_changed when the app was seen to react, otherwise unverified; ok alone only means the input was accepted. On unverified, look before repeating anything, above all a toggle.",
        "6. Stay out of the user's way: background tabs, Accessibility actions and background delivery never take focus, and a mutation yields with human_activity while the user is on the target. When no quiet route can do the work, retry with allow_while_user_active: true instead of stopping, then say what you interrupted. Never escalate when the user said not to interrupt them.",
        "7. Close what you opened (browser_close, sessions, recordings) on success and on failure, and report cleanup you could not verify.",
        "The decision model runs on OpenRouter and needs OPENROUTER_API_KEY. It is sent what the window or page shows, never secret_inputs or password fields.",
    ].joined(separator: "\n")

    /// Every name that can be called.
    public static var callableToolNames: [String] {
        observationTools + mutationTools + ChromeProfileComputerUseBackend.tools
            + desktopTools + inputTools + sessionTools + ["run_steps"]
    }

    /// Earlier names whose job a listed tool now does: click, type_text, press_key, move_cursor and
    /// get_cursor_position. Two families with different contracts for one action cost callers a
    /// failed call each time they mixed them, so only one is listed; the others still work.
    static let unlistedToolNames: Set<String> = ["left_click", "right_click", "type", "key", "mouse_move", "cursor_position"]

    public static var advertisedToolNames: [String] {
        callableToolNames.filter { !unlistedToolNames.contains($0) }
    }

    private let queue: ComputerUseHostQueue
    private let backend: any ComputerUseToolBackend
    private let jev: JevDecision
    private let browser: any ComputerUseToolBackend
    private let jevAvailable: @Sendable () -> Bool
    private let cua: CuaSpaces
    private let jevTransport: any JevTransport
    private let desktop: any ComputerUseToolBackend
    private let input: any ComputerUseToolBackend
    private let sessions: SessionToolsBackend
    private let stopRequestCount: @Sendable () -> Int
    private let appWindows: @Sendable (String) -> [ComputerUseNativeWindow]

    public init(
        queue: ComputerUseHostQueue = .shared,
        backend: any ComputerUseToolBackend = ComputerUseNativeHostBackend(),
        jev: JevDecision = JevDecision(),
        browser: any ComputerUseToolBackend = ChromeProfileComputerUseBackend(),
        jevAvailable: @escaping @Sendable () -> Bool = {
            TypeSafeJevTransport.isConfigured()
        },
        cua: CuaSpaces = CuaSpaces(),
        jevTransport: any JevTransport = TypeSafeJevTransport(),
        desktop: any ComputerUseToolBackend = DesktopToolsBackend(),
        input: any ComputerUseToolBackend = InputToolsBackend(),
        sessions: SessionToolsBackend = .shared,
        stopRequestCount: @escaping @Sendable () -> Int = {
            ComputerUseNativeHostBackend.NativePlatform.stopRequestCount()
        },
        appWindows: @escaping @Sendable (String) -> [ComputerUseNativeWindow] = {
            ComputerUseNativeHostBackend.NativePlatform.windows(ofApp: $0)
        }
    ) {
        self.queue = queue
        self.backend = backend
        self.jev = jev
        self.browser = browser
        self.jevAvailable = jevAvailable
        self.cua = cua
        self.jevTransport = jevTransport
        self.desktop = desktop
        self.input = input
        self.sessions = sessions
        self.stopRequestCount = stopRequestCount
        self.appWindows = appWindows
        let replay = self
        sessions.replayDispatcher = { name, arguments in
            await replay.replayCall(name: name, arguments: arguments)
        }
    }

    /// Called when the client goes away. An agent that never reached browser_close would leave
    /// its tab open with Chrome's debugging bar showing; nothing else is listening to close it.
    public func closeBrowser(extensionConnected: () -> Bool = { ChromeProfileConnection.hostListening() }) async {
        guard extensionConnected() else { return }
        _ = await browser.invoke(name: "browser_close", arguments: [:])
    }

    /// Re-enters tools/call so replayed turns take the same queue, guards and recording.
    private func replayCall(name: String, arguments: [String: Any]) async -> ComputerUseToolResult {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                      "params": ["name": name, "arguments": arguments]]
        guard let line = encode(request), let response = await handle(line),
              let data = response.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ComputerUseToolResult(text: "replay call failed", isError: true)
        }
        return ComputerUseToolResult.parseUpstream(object)
    }

    /// Overlay position in screen points for pixel-addressed calls.
    private static func actionPoint(_ arguments: [String: Any], pid: Int32?, windowID: UInt32?) -> CGPoint? {
        let pair = (arguments["coordinate"] as? [NSNumber]).flatMap { $0.count == 2 ? ($0[0].doubleValue, $0[1].doubleValue) : nil }
            ?? ((arguments["x"] as? NSNumber).flatMap { x in (arguments["y"] as? NSNumber).map { (x.doubleValue, $0.doubleValue) } })
        if pair == nil, let pid, let windowID, let id = arguments["element_id"] as? String,
           let element = ComputerUseNativeHostBackend.NativePlatform.element(
               target: ComputerUseNativeHostTarget(pid: pid, windowID: windowID), id: id) {
            var origin = CGPoint.zero, size = CGSize.zero
            let position = ComputerUseNativeHostBackend.NativePlatform.attribute(kAXPositionAttribute as CFString, from: element)
            let extent = ComputerUseNativeHostBackend.NativePlatform.attribute(kAXSizeAttribute as CFString, from: element)
            if let position, let extent, CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(extent) == AXValueGetTypeID(),
               AXValueGetValue(position as! AXValue, .cgPoint, &origin), AXValueGetValue(extent as! AXValue, .cgSize, &size) {
                return CGPoint(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
            }
        }
        guard let (x, y) = pair else { return nil }
        if arguments["scope"] as? String == "desktop" { return CGPoint(x: x, y: y) }
        guard let pid, let windowID,
              let window = ComputerUseNativeHostBackend.NativePlatform.listWindows(bundleID: nil, pid: pid)
                .first(where: { $0.target == ComputerUseNativeHostTarget(pid: pid, windowID: windowID) }) else { return nil }
        let scale = NSScreen.screens.first { $0.frame.intersects(window.bounds) }?.backingScaleFactor ?? 2
        return CGPoint(x: window.bounds.minX + x / scale, y: window.bounds.minY + y / scale)
    }

    private func recorded(_ name: String, _ arguments: [String: Any],
                          _ perform: () async -> ComputerUseToolResult) async -> ComputerUseToolResult {
        guard Self.recordedTools.contains(name) else { return await perform() }
        let pid = Self.targetPID(from: arguments) ?? ComputerUseNativeHostBackend.exactInt32(arguments["pid"])
        let window = ComputerUseNativeHostBackend.exactUInt32(arguments["target_window_id"])
            ?? ComputerUseNativeHostBackend.exactUInt32(arguments["window_id"])
        return await sessions.aroundAction(tool: name, arguments: arguments, targetPID: pid, windowID: window,
                                           point: Self.actionPoint(arguments, pid: pid, windowID: window), perform: perform)
    }

    public func handle(_ line: String) async -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let data = trimmed.data(using: .utf8),
              let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return errorReply(id: nil, code: -32700, message: "parse error")
        }
        let id = message["id"]
        guard let method = message["method"] as? String else {
            return id == nil ? nil : errorReply(id: id, code: -32600, message: "invalid request")
        }
        if id == nil || method.hasPrefix("notifications/") { return nil }
        switch method {
        case "initialize":
            return reply(id: id, result: [
                "protocolVersion": "2024-11-05",
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": Self.serverName, "version": "1"],
                "instructions": Self.instructions,
            ])
        case "tools/list":
            return reply(id: id, result: ["tools": Self.toolCatalog()])
        case "tools/call":
            let params = message["params"] as? [String: Any]
            let name = params?["name"] as? String ?? ""
            let arguments = params?["arguments"] as? [String: Any] ?? [:]
            guard Self.callableToolNames.contains(name) else {
                return errorReply(id: id, code: -32602, message: "unknown tool: \(name)")
            }
            if let refusal = Self.unknownArgument(name: name, arguments: arguments) {
                let result = ComputerUseToolResult(text: refusal, isError: true)
                return reply(id: id, result: ["content": result.jsonContent(), "isError": true])
            }
            if name == "run_steps" || name == "wait_for" {
                let result = name == "run_steps" ? await runSteps(arguments) : await waitFor(arguments)
                return reply(id: id, result: ["content": result.jsonContent(), "isError": result.isError])
            }
            // Its front window is meant; the reply names it, so the next call can address it exactly.
            if Self.appTools.contains(name), let app = arguments["target_app"] as? String, arguments["target_window_id"] == nil {
                let windows = appWindows(app)
                var result: ComputerUseToolResult
                if let window = windows.first {
                    var exact = arguments
                    exact["target_app"] = nil
                    exact["target_pid"] = Int(window.target.pid)
                    exact["target_window_id"] = Int(window.target.windowID)
                    result = await replayCall(name: name, arguments: exact)
                    let others = windows.dropFirst().prefix(10).map { "\($0.target.windowID) \"\($0.title)\"" }
                    if !others.isEmpty { result.content.append(.text("other windows of this app (pid \(window.target.pid)): " + others.joined(separator: ", "))) }
                } else {
                    result = await backend.invoke(name: "list_windows", arguments: ["target_app": app])
                    result = ComputerUseToolResult(text: result.content.last?.text ?? "No window of \(app) now.", isError: true)
                }
                return reply(id: id, result: ["content": result.jsonContent(), "isError": result.isError])
            }
            if Self.sessionTools.contains(name) {
                let result = await sessions.invoke(name: name, arguments: arguments)
                return reply(id: id, result: ["content": result.jsonContent(), "isError": result.isError])
            }
            if Self.desktopTools.contains(name) || Self.inputTools.contains(name) {
                let tool = Self.desktopTools.contains(name) ? desktop : input
                let pid = Self.targetPID(from: arguments) ?? ComputerUseNativeHostBackend.exactInt32(arguments["pid"])
                do {
                    // `session` drives the overlay and recording only; backends validate their own keys.
                    let toolArguments = arguments.filter { $0.key != "session" }
                    let result = try await queue.withExclusive(kind: Self.recordedTools.contains(name) ? .mutation : .observation, targetPID: pid) {
                        await recorded(name, arguments) { await tool.invoke(name: name, arguments: toolArguments) }
                    }
                    return reply(id: id, result: ["content": result.jsonContent(), "isError": result.isError])
                } catch is CancellationError {
                    return errorReply(id: id, code: -32800, message: "computer-use call cancelled")
                } catch {
                    return errorReply(id: id, code: -32000, message: String(describing: error))
                }
            }
            if ChromeProfileComputerUseBackend.tools.contains(name) {
                var result = await recorded(name, arguments) { await browser.invoke(name: name, arguments: arguments.filter { $0.key != "session" }) }
                if !result.isError, let query = arguments["query"] as? String, result.content.first?.text?.contains(Self.noPageRow) == true,
                   let page = Self.object(await browser.invoke(name: "browser_snapshot", arguments: ["elements": false, "peek": true, "deliver": true, "limit": 200_000])), let rows = page["rows"] as? String,
                   let closest = await closestRows(to: query, in: rows.components(separatedBy: "\n")) {
                    result.content[0] = .text(result.content[0].text!.replacingOccurrences(of: Self.noPageRow, with: closest))
                }
                return reply(id: id, result: ["content": result.jsonContent(), "isError": result.isError])
            }
            if name == "cua_status" {
                let result = ComputerUseToolResult(text: encode(cua.status()) ?? "{}")
                return reply(id: id, result: ["content": result.jsonContent(), "isError": false])
            }
            let kind: ComputerUseHostQueue.Kind = Self.mutationTools.contains(name) ? .mutation : .observation
            let targetPID = Self.targetPID(from: arguments)
            if name == "run_subtask" {
                let began = DispatchTime.now()
                let target = ComputerUseNativeHostBackend.exactInt32(arguments["target_pid"]).flatMap { pid in
                    ComputerUseNativeHostBackend.exactUInt32(arguments["target_window_id"]).flatMap { window in
                        pid > 0 && window > 0 ? ComputerUseNativeHostTarget(pid: pid, windowID: window) : nil
                    }
                }
                let inBrowser = arguments["browser"] as? Bool == true
                guard inBrowser != (target != nil) else {
                    return errorReply(id: id, code: -32602, message: "give either browser: true, or target_app, or target_pid and target_window_id")
                }
                let subtask: Subtask
                do {
                    subtask = try Subtask.parse(arguments)
                } catch {
                    let text = SecretRedactor(rawArguments: arguments).redact(String(describing: error))
                    let result = ComputerUseToolResult(text: text, isError: true)
                    return reply(id: id, result: ["content": result.jsonContent(), "isError": true])
                }
                guard jevAvailable() else {
                    let result = ComputerUseToolResult(
                        text: "run_subtask needs OPENROUTER_API_KEY or a Jev key; use jev_decide for LLM-driven steps", isError: true)
                    return reply(id: id, result: ["content": result.jsonContent(), "isError": true])
                }
                var tabOpenedBefore: String?
                if inBrowser, let url = arguments["url"] {
                    let opened = await browser.invoke(name: "browser_open", arguments: ["url": url, "elements": false])
                    guard !opened.isError else { return reply(id: id, result: ["content": opened.jsonContent(), "isError": true]) }
                    tabOpenedBefore = Self.object(opened)?["tab_opened"] as? String
                }
                let backend = backend, queue = queue
                var output = await SubtaskRunner(
                    backend: backend, browser: browser, transport: jevTransport, queue: queue,
                    image: target.map { target in { @Sendable in
                        (try? await queue.withExclusive(kind: .observation, targetPID: target.pid) {
                            await DecisionImage.capture(backend, pid: target.pid, windowID: target.windowID)
                        }) ?? (nil, "capture_unavailable")
                    } }
                ).run(target: target, subtask: subtask, dryRun: subtask.dryRun, logPath: arguments["log_path"] as? String, since: began)
                if output["tab_opened"] == nil { output["tab_opened"] = tabOpenedBefore }
                let result = ComputerUseToolResult(text: encode(output) ?? "{}")
                return reply(id: id, result: ["content": result.jsonContent(), "isError": false])
            }
            if name == "jev_decide" {
                guard let goal = arguments["goal"] as? String, !goal.isEmpty else {
                    return errorReply(id: id, code: -32602, message: "goal is required")
                }
                if let raw = arguments["browser"],
                   !((raw as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false) {
                    return errorReply(id: id, code: -32602, message: "browser must be boolean")
                }
                let browserMode = arguments["browser"] as? Bool == true
                var allowedRisks = Set<RiskCategory>()
                var minConfidence = 0.0
                var minMargin = 0.0
                do {
                    if let raw = arguments["allowed_risks"] {
                        guard let names = raw as? [String] else {
                            throw SubtaskError.invalid(field: "allowed_risks", reason: "must be an array of strings")
                        }
                        for name in names {
                            guard let category = RiskCategory(rawValue: name) else {
                                throw SubtaskError.invalid(field: "allowed_risks", reason: "'\(name)' is not one of delete, send, purchase, close")
                            }
                            allowedRisks.insert(category)
                        }
                    }
                    for (field, key) in [("min_confidence", 0), ("min_margin", 1)] {
                        guard let raw = arguments[field] else { continue }
                        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                              number.doubleValue.isFinite, (0...1).contains(number.doubleValue) else {
                            throw SubtaskError.invalid(field: field, reason: "must be a number between 0 and 1")
                        }
                        if key == 0 { minConfidence = number.doubleValue } else { minMargin = number.doubleValue }
                    }
                } catch {
                    let result = ComputerUseToolResult(text: String(describing: error), isError: true)
                    return reply(id: id, result: ["content": result.jsonContent(), "isError": true])
                }
                do {
                    let observation = try await queue.withExclusive(kind: .observation, targetPID: targetPID) {
                        // The caller gets advice and not the page, so nothing on it counts as told.
                        if browserMode { return await browser.invoke(name: "browser_snapshot", arguments: ["elements": true, "peek": true, "deliver": true]) }
                        return await backend.invoke(name: "get_ui_tree", arguments: arguments.merging(["ocr": "never"]) { _, new in new })
                    }
                    guard !observation.isError, let text = observation.content.first?.text else {
                        return reply(id: id, result: ["content": observation.jsonContent(), "isError": true])
                    }
                    let outputFromModel: [String: Any]
                    if browserMode {
                        guard let data = text.data(using: .utf8),
                              let snapshot = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                            throw JevDecisionError.invalidObservation
                        }
                        var proposal: [String: Any]
                        if jevAvailable() {
                            proposal = try await jev.adviseBrowser(goal: goal, snapshot: snapshot, allowedRisks: allowedRisks,
                                                                 minConfidence: minConfidence, minMargin: minMargin).jsonObject()
                        } else {
                            proposal = try jev.localBrowserFallback(snapshot: snapshot, allowedRisks: allowedRisks)
                        }
                        outputFromModel = proposal
                    } else if jevAvailable() {
                        var image: JevDecision.ImageSource?
                        if let pid = ComputerUseNativeHostBackend.exactInt32(arguments["target_pid"]),
                           let window = ComputerUseNativeHostBackend.exactUInt32(arguments["target_window_id"]) {
                            let backend = backend, queue = queue
                            image = {
                                (try? await queue.withExclusive(kind: .observation, targetPID: pid) {
                                    await DecisionImage.capture(backend, pid: pid, windowID: window)
                                }) ?? (nil, "capture_unavailable")
                            }
                        }
                        outputFromModel = try await jev.advise(
                            goal: goal, observation: text, allowedRisks: allowedRisks,
                            minConfidence: minConfidence, minMargin: minMargin, image: image).jsonObject()
                    } else {
                        outputFromModel = try jev.localFallback(observation: text, allowedRisks: allowedRisks)
                    }
                    var output = outputFromModel
                    if let prefix = text.range(of: "\nui_tree: "),
                       let header = text[..<prefix.lowerBound].data(using: .utf8),
                       let status = try? JSONSerialization.jsonObject(with: header) as? [String: Any],
                       let token = status["state_token"] as? String {
                        output["expected_state_token"] = token
                    }
                    let result = ComputerUseToolResult(text: encode(output) ?? "{}")
                    return reply(id: id, result: ["content": result.jsonContent(), "isError": false])
                } catch {
                    let result = ComputerUseToolResult(text: String(describing: error), isError: true)
                    return reply(id: id, result: ["content": result.jsonContent(), "isError": true])
                }
            }
            do {
                var result = try await queue.withExclusive(kind: kind, targetPID: targetPID) {
                    await recorded(name, arguments) { await backend.invoke(name: name, arguments: arguments) }
                }
                // Only a query that finds nothing on screen pays for the rows scrolled out of view.
                if name == "get_ui_tree", !result.isError, let text = result.content.first?.text,
                   UITreeRows.missesHiddenRows(result: text, query: arguments["query"] as? String) {
                    result = try await queue.withExclusive(kind: kind, targetPID: targetPID) {
                        await ComputerUseNativeHostBackend.NativePlatform.$rowNeedles.withValue(UITreeRows.needles(arguments["query"] as? String)) {
                            await backend.invoke(name: name, arguments: arguments.merging(["ocr": "never"]) { _, new in new })
                        }
                    }
                }
                // Callers read rows; the tools inside this server that parse the tree ask the backend directly.
                if name == "get_ui_tree", !result.isError, arguments["format"] as? String != "json", let text = result.content.first?.text {
                    let limit = (arguments["max_elements"] as? NSNumber)?.intValue ?? UITreeRows.defaultMaxElements
                    var rows = UITreeRows.rewrite(result: text, maxElements: limit, query: arguments["query"] as? String,
                                                  actionsOf: Self.actionReader(arguments))
                    if rows.contains("… " + UITreeRows.noMatch), let query = arguments["query"] as? String, let tree = UITreeRows.tree(in: text),
                       let all = UITreeRows.render(tree: String(tree), maxElements: UITreeRows.maximumElements),
                       let closest = await closestRows(to: query, in: all.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }) {
                        rows = rows.replacingOccurrences(of: UITreeRows.noMatch, with: closest)
                    }
                    result.content[0] = .text(rows)
                }
                if ["get_ui_tree", "screenshot", "doctor"].contains(name), let hint = Self.browserToolsHint(pid: targetPID) {
                    result.content.append(.text(hint))
                }
                return reply(id: id, result: [
                    "content": result.jsonContent(),
                    "isError": result.isError,
                ])
            } catch is CancellationError {
                return errorReply(id: id, code: -32800, message: "computer-use call cancelled")
            } catch {
                return errorReply(id: id, code: -32000, message: String(describing: error))
            }
        default:
            return errorReply(id: id, code: -32601, message: "method not found: \(method)")
        }
    }

    /// What the extension answers a query that found nothing with.
    static let noPageRow = "no row matches the query"

    private static func object(_ result: ComputerUseToolResult) -> [String: Any]? {
        guard !result.isError, let text = result.content.first?.text else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }

    /// A query that no row contains, tried by its meaning: the caller asked for "Save" and the button says "Salvar".
    private func closestRows(to query: String, in rows: [String]) async -> String? {
        guard jevAvailable(), let found = try? await jev.find(query, in: rows.map(UITreeRows.withoutValue)), !found.indices.isEmpty else { return nil }
        return "no row contains the query; closest in meaning, chosen by \(found.engine ?? "the decision model"):\n"
            + found.indices.map { rows[$0] }.joined(separator: "\n")
    }

    /// Looks until the conditions hold, then returns what changed since the caller last read the window or page.
    private func waitFor(_ arguments: [String: Any]) async -> ComputerUseToolResult {
        let stops = stopRequestCount()
        let stillness = WaitFor.Stillness()
        let criteria = arguments["criteria"] as? [String]
        let inBrowser = arguments["browser"] as? Bool == true
        let app = arguments["target_window_id"] == nil ? arguments["target_app"] as? String : nil
        var target = ComputerUseNativeHostBackend.exactInt32(arguments["target_pid"]).flatMap { pid in
            ComputerUseNativeHostBackend.exactUInt32(arguments["target_window_id"]).map { ComputerUseNativeHostTarget(pid: pid, windowID: $0) }
        }
        let before = target.flatMap { NativeSnapshotStore.shared.tree(target: $0, token: nil) }
        // Coming back a moment early shows the caller the screen; not coming back costs the whole wait.
        // Before the thing happens the model answers under 0.05, so even odds are already a yes.
        func likely(_ check: [String: Any]) -> Bool { (check["probability"] as? Double ?? 0) >= 0.5 }

        func page() async throws -> WaitFor.Look {
            let reply = await browser.invoke(name: "browser_snapshot", arguments: ["peek": true, "limit": criteria == nil ? 200_000 : 150_000, "elements": criteria != nil, "wait_seconds": WaitFor.lookSeconds])
            if reply.isError, reply.content.first?.text?.contains("timed out") == true { return .init(unmet: ["an answer from Chrome"]) }
            guard let page = Self.object(reply) else { throw WaitFor.Failure(description: reply.content.first?.text ?? "the page could not be read") }
            if let dialog = page["dialog"] as? [String: Any] { return .init(unmet: ["dialog"], ended: "a JavaScript dialog is open: \(dialog["message"] ?? "")") }
            let rows = page["rows"] as? String ?? "", title = page["title"] as? String ?? ""
            var unmet = WaitFor.unmet(rows: rows, title: title, url: page["url"] as? String ?? "", arguments)
            if arguments["stable"] as? Bool == true, !stillness.holds(rows) { unmet.append("stable") }
            guard unmet.isEmpty, let criteria else { return .init(unmet: unmet) }
            let elements = (page["elements"] as? [[String: Any]] ?? []).compactMap { item in (item["role"] as? String).flatMap { role in (item["name"] as? String).map { (role: role, label: $0) } } }
            let checks: [[String: Any]]
            do {
                checks = try await jev.verify(criteria: criteria, title: title, labels: elements,
                                              text: rows.components(separatedBy: "\n").filter { !$0.hasPrefix("[") }, available: jevAvailable())
            } catch let error as JevDecisionError {
                // The next look may get one; a refusal stays what it is.
                if case .rejected = error { throw error }
                return .init(unmet: ["an answer from the decision model: \(error)"])
            }
            return .init(unmet: checks.filter { !likely($0) }.compactMap { $0["criterion"] as? String })
        }
        func window() async throws -> WaitFor.Look {
            if let app {
                let wanted = arguments["title_contains"] as? String
                target = appWindows(app).first { window in wanted.map { window.title.contains($0) } ?? true }?.target
            }
            let closing = arguments["window_exists"] as? Bool == false
            guard let target else { return .init(unmet: closing ? [] : ["window of \(app ?? "the target")"]) }
            let address: [String: Any] = ["target_pid": Int(target.pid), "target_window_id": Int(target.windowID)]
            func check(_ expect: [String: Any]) async throws -> [String] {
                let reply = try await queue.withExclusive(kind: .observation, targetPID: target.pid) {
                    await input.invoke(name: "verify_state", arguments: address.merging(["expect": expect]) { old, _ in old })
                }
                guard let checks = Self.object(reply)?["checks"] as? [[String: Any]] else { throw WaitFor.Failure(description: reply.content.first?.text ?? "the window could not be read") }
                return checks.filter { $0["result"] as? String != "pass" && !likely($0) }.compactMap { $0["check"] as? String ?? $0["criterion"] as? String }
            }
            var unmet = try await check(arguments.filter { ["text", "text_gone", "title_contains"].contains($0.key) && !closing }
                .merging(["window_exists": !closing]) { old, _ in old })
            if unmet.contains("window_exists"), !closing, app == nil { return .init(unmet: unmet, ended: "the window is gone") }
            if arguments["stable"] as? Bool == true, !closing {
                let read = try await queue.withExclusive(kind: .observation, targetPID: target.pid) {
                    await backend.invoke(name: "get_ui_tree", arguments: address.merging(["ocr": "never"]) { old, _ in old })
                }
                if !stillness.holds(read.content.first?.text.flatMap { UITreeRows.tree(in: $0).map(String.init) } ?? "") { unmet.append("stable") }
            }
            if unmet.isEmpty, let criteria, !closing { unmet = try await check(["criteria": criteria]) }
            return .init(unmet: unmet)
        }

        do {
            let seconds = try WaitFor.seconds(arguments)
            guard inBrowser || app != nil || target != nil else { throw WaitFor.Failure(description: "give browser: true, target_app, or target_pid and target_window_id") }
            if let criteria = arguments["criteria"] {
                guard let criteria = criteria as? [String], (1...8).contains(criteria.count), criteria.allSatisfy({ !$0.isEmpty && $0.count <= 200 }) else {
                    throw WaitFor.Failure(description: "criteria must be 1-8 nonempty strings of at most 200 characters")
                }
                guard jevAvailable() else { throw WaitFor.Failure(description: "criteria need OPENROUTER_API_KEY or a Jev key; wait for text, text_gone, title_contains or stable instead") }
            }
            let answerBy = DispatchTime.now().uptimeNanoseconds + UInt64(WaitFor.answerSeconds * 1_000_000_000)
            let (found, waited) = try await TypeSafeJevTransport.$deadline.withValue(answerBy) {
                try await WaitFor.poll(seconds: seconds, every: criteria == nil ? 0.3 : 1,
                                       stopped: { stopRequestCount() != stops }, look: inBrowser ? page : window)
            }
            var header: [String: Any] = ["met": found.unmet.isEmpty, "waited_ms": waited]
            if !found.unmet.isEmpty { header["unmet"] = found.unmet }
            if let ended = found.ended { header["reason"] = ended }
            var shown = ""
            if inBrowser {
                shown = await browser.invoke(name: "browser_snapshot", arguments: ["changes": true, "wait_seconds": WaitFor.lookSeconds]).content.first?.text ?? ""
            } else if let target {
                let address: [String: Any] = ["target_pid": Int(target.pid), "target_window_id": Int(target.windowID), "ocr": "never"]
                let read = try await queue.withExclusive(kind: .observation, targetPID: target.pid) { await backend.invoke(name: "get_ui_tree", arguments: address) }
                if !read.isError, let text = read.content.first?.text, let tree = UITreeRows.tree(in: text),
                   let window = try? JSONSerialization.jsonObject(with: Data(text.prefix { $0 != "\n" }.utf8)) as? [String: Any] {
                    header.merge(window.filter { ["target_pid", "target_window_id", "state_token"].contains($0.key) }) { old, _ in old }
                    shown = before.flatMap { UITreeRows.changes(from: $0, to: String(tree)) }.map { "changes:\n" + $0 }
                        ?? "ui_tree:\n" + (UITreeRows.render(tree: String(tree), maxElements: 80) ?? "")
                }
            }
            return ComputerUseToolResult(text: (encode(header) ?? "{}") + "\n" + shown)
        } catch { return ComputerUseToolResult(text: String(describing: error), isError: true) }
    }

    /// Reads the actions of an element of the tree just delivered; nil when that tree is not a live window's.
    private static func actionReader(_ arguments: [String: Any]) -> ((String) -> [String])? {
        guard let pid = targetPID(from: arguments), let window = ComputerUseNativeHostBackend.exactUInt32(arguments["target_window_id"]) else { return nil }
        let elements = NativeSnapshotStore.shared.deliveredElements(target: .init(pid: pid, windowID: window))
        guard !elements.isEmpty else { return nil }
        return { id in
            guard let element = NativeElementID.index(id).flatMap({ elements[$0] }) else { return [] }
            return ComputerUseNativeHostBackend.NativePlatform.actionNames(of: element)
        }
    }

    /// An argument that is dropped in silence looks like it was honored (a screenshot `width` was).
    static func unknownArgument(name: String, arguments: [String: Any]) -> String? {
        guard let properties = inputSchema(for: name)["properties"] as? [String: Any] else { return nil }
        guard let unknown = arguments.keys.sorted().first(where: { properties[$0] == nil && $0 != "session" }) else { return nil }
        return "unknown argument: \(unknown); accepted: \(properties.keys.sorted().joined(separator: ", "))"
    }

    /// Reads that take the name of an app in place of a window id.
    static let appTools: Set<String> = [screenshotTool, "get_ui_tree", "verify_state", "wait_for", "jev_decide", "run_subtask", "doctor"]

    static let maximumSteps = 32

    /// Several calls in one round trip, stopping at the first that fails, with one read at the end.
    /// Each step goes through tools/call, so it gets the same queue, guards and recording.
    private func runSteps(_ arguments: [String: Any]) async -> ComputerUseToolResult {
        guard let steps = arguments["steps"] as? [[String: Any]], !steps.isEmpty, steps.count <= Self.maximumSteps else {
            return ComputerUseToolResult(text: "steps must be 1 to \(Self.maximumSteps) objects of {tool, arguments}", isError: true)
        }
        var results: [[String: Any]] = []
        var images: [ComputerUseContentPart] = []
        var failed: Int?
        let initialStopRequests = stopRequestCount()
        for (index, step) in steps.enumerated() {
            if index > 0, stopRequestCount() != initialStopRequests {
                results.append(["tool": step["tool"] as? String ?? "", "ok": false, "text": "stopped: the user pressed Esc twice"])
                failed = index
                break
            }
            guard let tool = step["tool"] as? String, Self.callableToolNames.contains(tool),
                  !["run_steps", "run_subtask", "replay_trajectory"].contains(tool) else {
                results.append(["tool": step["tool"] as? String ?? "", "ok": false, "text": "not a tool that can run as a step"])
                failed = index
                break
            }
            let last = index + 1 == steps.count
            let result = await NativeSettle.$pace.withValue(!last ? .betweenSteps : arguments["observe"] == nil ? .full : .beforeRead) {
                await replayCall(name: tool, arguments: step["arguments"] as? [String: Any] ?? [:])
            }
            let text = result.content.compactMap(\.text).joined(separator: "\n")
            results.append(["tool": tool, "ok": !result.isError, "text": String(text.prefix(last ? 6_000 : 1_200))])
            images = result.content.filter { $0.type == "image" }
            if result.isError { failed = index; break }
        }
        var output: [String: Any] = ["completed": failed ?? steps.count, "total": steps.count, "results": results]
        if let failed { output["failed_step"] = failed }
        if let observe = arguments["observe"] as? [String: Any] {
            let read = await replayCall(name: "get_ui_tree", arguments: observe.merging(["ocr": "never"]) { current, _ in current })
            output["observation"] = read.content.compactMap(\.text).joined(separator: "\n")
        }
        return ComputerUseToolResult(content: [.text(encode(output) ?? "{}")] + images, isError: failed != nil)
    }

    public static func toolCatalog() -> [[String: Any]] {
        advertisedToolNames.map { name in
            var schema = inputSchema(for: name)
            if recordedTools.contains(name), var properties = schema["properties"] as? [String: Any], properties["session"] == nil {
                properties["session"] = ["type": "string", "description": "Session id from start_session; shows its agent cursor and records the turn."]
                schema["properties"] = properties
            }
            return [
                "name": name,
                "description": description(for: name),
                "inputSchema": schema,
            ]
        }
    }

    private static func description(for name: String) -> String {
        switch name {
        case screenshotTool:
            return "Capture the target window, scaled to max_image_dimension on its long edge. The result states image_size; click coordinates are pixels of that image, top-left origin."
        case "zoom":
            return "Return an exact integral pixel crop from the target window; crop coordinates and returned image coordinates use a top-left origin."
        case leftClickTool:
            return "Click a screenshot pixel coordinate in the exact target window using Accessibility when hit-testable. If hit testing cannot identify an AX element, uses CGEvent only when that exact target window is already focused; requires a fresh screenshot state token."
        case typeTool:
            return "Type Unicode text into a settable AX-focused element in the exact background target."
        case "right_click":
            return "Right-click a screenshot pixel coordinate in the exact target window; requires a fresh screenshot state token and the exact target window must already be focused."
        case "mouse_move":
            return "Move the pointer to a screenshot pixel coordinate in the exact focused target window; requires a fresh screenshot state token."
        case "scroll":
            return "Scroll at a screenshot pixel coordinate in the exact focused target window using bounded delta_x and delta_y; requires a fresh screenshot state token."
        case "key":
            return "Send one allowlisted key with optional command/control/option/shift modifiers only while the exact target app and window are already focused; requires a fresh state token and never focuses or activates the target."
        case "cursor_position":
            return "Read the current pointer position."
        case "list_windows":
            return "List on-screen windows, optionally of one app (target_app: name or bundle id). Not needed before a read: those take target_app themselves."
        case "get_ui_tree":
            return "Accessibility tree for a window, one row per element: - [ax_<n>] role \"title\" (description) = \"value\". target_app alone is enough to read an app's front window. Use the ax_<n> id with click, type_text, press_key, click_element or set_value; it keeps meaning the element you read even if the window changes. Returns max_elements rows (default \(UITreeRows.defaultMaxElements)); pass query to read only what you need. Optional ocr auto, always or never (needs Screen Recording) appends an \"ocr:\" line. Contains private screen text."
        case "wait_for":
            return "Wait until a condition holds in a window or, with browser:true, in the owned Chrome tab, then return what changed since your last read. Use it instead of sleeping. All given conditions must hold together; timeout_seconds 0 checks once. met is false when the time ran out."
        case "jev_decide":
            return "Ask the decision model for one next step without taking it; run_subtask also takes it and goes on. browser:true looks at the owned Chrome tab and proposes a control by ref. Native mode needs a window and sends filtered labels plus a window screenshot (1024 px; none with a password field; see image_attached). With a key, nace-ai/drex-max-v2 (liquid/d1.3-ultra on fallback; see engine and fallback_reason) answers with one action, WAIT, DONE, NEEDS_AGENT or BLOCKED, plus runner-up alternatives, risk signals and a BLOCKED reason. Without a key, returns unambiguous labeled candidates for you to decide. Neither path posts input."
        case "run_subtask":
            return "Use this first for anything of two or more steps in one window or Chrome tab. Give the goal and where: target_app (or target_pid and target_window_id), or browser:true with an optional url. A fast decision model (nace-ai/drex-max-v2, liquid/d1.3-ultra on fallback; needs OPENROUTER_API_KEY or a Jev key) reads the screen, presses and fills one step after another at about a second each, checks that the goal is reached and returns the final screen, so you need not read it again. Literal text comes only from inputs or from double quotes in the goal; secret_inputs are typed but never sent to the model or returned. Risky controls (delete, send, purchase, close) are withheld unless in allowed_risks. Ends with SUBTASK_COMPLETE, BLOCKED, NEEDS_INPUT, NEEDS_AGENT or DRY_RUN and a reason; go on from its screen with the other tools. The text on the screen, field values and, when that leaves it stuck, a window screenshot (never with a password field) are sent to the model. Stops on human activity, when Esc is pressed twice within 1 s, and after \(Int(SubtaskRunner.maximumSeconds)) s; call it again to go on."
        case "click_element":
            return "Press an AX element in the exact background target, by element_id (ax_<n> of any read, with your latest state token) or by role and label; a row or cell of a list is selected. Returns the rows that changed."
        case "set_value":
            return "Set the AX value of the unique element with this role and label in the exact background target: text for fields and combo boxes, a number for sliders, 0/1 for checkboxes, or an item title for AXPopUpButton (opened and pressed via AX). Optional submit_key ENTER or TAB is posted only if the exact window is already focused (ENTER falls back to AXConfirm). Waits for the UI to settle and returns the rows that changed and a fresh state token."
        case "menu_shortcut":
            return "Press the enabled menu bar item bound to a keyboard chord such as MOD+S (MOD=Cmd, CTRL, ALT, SHIFT) via AX, without focusing the window. MOD+A in a focused text field selects all text. Fails with \"no enabled menu item has this shortcut\". Returns the rows that changed and a fresh state token."
        case "restore_window":
            return "Explicitly restore and focus the exact PID/window; requires its fresh state token and returns a new observation. Use that new token for subsequent actions."
        case "browser_open":
            return "Open an HTTP(S) URL in your own background tab of the connected Chrome profile and return the page once it is ready, as rows: text as it is, controls as [ref] role \"name\" = \"value\". Refs stay valid while the page does. Opening again reuses the tab, unless the user took it. Call browser_close on this same connection when finished or on error (Chrome shows its debugging bar until then)."
        case "browser_snapshot":
            return "Read the whole page in the owned Chrome background tab, or only the rows that match query. Not needed after an action, which already returns what changed. May contain private page text."
        case "browser_act":
            return "Click, fill (replaces the value; also picks a select option by text), type or scroll in the owned background tab by ref, with DOM events. Waits for the page to settle and returns the rows that changed. Yields with human_activity if the user selects the tab; confirm consequential actions."
        case "browser_close":
            return "Release the session and best-effort close its tab if it remains inactive and has not been selected by the user. Check closed separately from released, then verify browser_status; release alone is not proof of removal. Chrome cannot make this activity check and removal atomic, so a selection racing with removal may still be closed."
        case "browser_status":
            return "Report whether the Chrome extension is installed, connected and current: state is connected, busy, outdated, not_connected or not_installed, with a hint for the last four. Never fails; answers within 2 seconds."
        case "doctor":
            return "Permission and native-backend diagnostics."
        case "run_steps":
            return "Run up to \(maximumSteps) tool calls you already know in order in one round trip, stopping at the first that fails: steps:[{tool, arguments}]. The last step returns what all of them changed, or its image; observe adds one get_ui_tree read with those arguments. A step cannot be run_steps, run_subtask or replay_trajectory. Pressing Esc twice within 1 s stops it before the next step."
        case "cua_status":
            return "Read-only: report whether the cua CLI is installed and which cua Spaces are registered. When available, prefer a Space via the cua MCP server for tasks that do not need the user's real apps or sessions."
        default:
            return DesktopToolsBackend.description(for: name) ?? InputToolsBackend.description(for: name)
                ?? SessionToolsBackend.description(for: name) ?? ChromeProfileComputerUseBackend.description(for: name) ?? name
        }
    }

    private static func inputSchema(for name: String) -> [String: Any] {
        var schema = exactSchema(for: name)
        guard appTools.contains(name) else { return schema }
        var properties = schema["properties"] as? [String: Any] ?? [:]
        properties["target_app"] = ["type": "string", "description": "App name or bundle id. Enough by itself: its front window is meant, and the reply gives target_pid and target_window_id."]
        schema["properties"] = properties
        schema["required"] = (schema["required"] as? [String] ?? []).filter { !["target_pid", "target_window_id"].contains($0) }
        return schema
    }

    private static func exactSchema(for name: String) -> [String: Any] {
        var targeting: [String: Any] = [
            "target_app": ["type": "string", "description": "App name or bundle id the window must belong to."],
            "target_pid": ["type": "integer"],
            "target_window_id": ["type": "integer"],
            "expected_state_token": ["type": "string"],
        ]
        if mutationTools.contains(name) {
            targeting["allow_while_user_active"] = ChromeProfileComputerUseBackend.allowWhileUserActive
        }
        if let schema = DesktopToolsBackend.inputSchema(for: name) ?? InputToolsBackend.inputSchema(for: name)
            ?? SessionToolsBackend.inputSchema(for: name) ?? ChromeProfileComputerUseBackend.inputSchema(for: name) {
            return schema
        }
        switch name {
        case "browser_open":
            return ["type": "object", "properties": ["url": ["type": "string"], "query": ChromeProfileComputerUseBackend.afterQuery], "required": ["url"]]
        case "browser_act":
            return ["type": "object", "properties": [
                "action": ["type": "string", "enum": ["click", "fill", "type", "scroll"]],
                "ref": ["type": "string"], "text": ["type": "string"],
                "delta_x": ["type": "number"], "delta_y": ["type": "number"],
                "query": ChromeProfileComputerUseBackend.afterQuery,
                "allow_while_user_active": ChromeProfileComputerUseBackend.allowWhileUserActive,
            ], "required": ["action"]]
        case "browser_snapshot":
            return ["type": "object", "properties": [
                "allow_while_user_active": ChromeProfileComputerUseBackend.allowWhileUserActive,
                "query": ["type": "string", "description": "Case-insensitive part of a row: text, or a control's role, name or value; a|b for alternatives. Returns only the matching rows, with where links go. When no row contains it, the decision model looks for the closest in meaning."],
            ]]
        case "browser_close", "browser_status", "cua_status":
            return ["type": "object", "properties": [String: Any]()]
        case screenshotTool:
            return [
                "type": "object",
                "properties": targeting.merging([
                    "max_image_dimension": ["type": "integer", "minimum": 0, "description": "Long-edge limit in pixels for the returned image; default \(ComputerUseNativeHostBackend.defaultMaxImageDimension) unless configured, 0 for the native frame."],
                ]) { _, new in new },
                "required": ["target_pid", "target_window_id"],
            ]
        case "zoom":
            return [
                "type": "object",
                "properties": targeting.merging([
                    "region": ["type": "array", "description": "Integral [x,y,width,height] pixels in the full window image, top-left origin.", "items": ["type": "integer"]],
                ]) { _, new in new },
                "required": ["target_pid", "target_window_id", "region"],
            ]
        case leftClickTool:
            return [
                "type": "object",
                "properties": targeting.merging([
                    "coordinate": ["type": "array", "description": "Pixel coordinates relative to the returned screenshot or zoom image, top-left origin.", "items": ["type": "number"]],
                ]) { _, new in new },
                "required": ["target_pid", "target_window_id", "expected_state_token", "coordinate"],
            ]
        case typeTool:
            return [
                "type": "object",
                "properties": targeting.merging(["text": ["type": "string"]]) { _, new in new },
                "required": ["target_pid", "target_window_id", "expected_state_token", "text"],
            ]
        case "click_element":
            return [
                "type": "object",
                "properties": targeting.merging([
                    "role": ["type": "string"],
                    "label": ["type": "string"],
                    "element_id": ["type": "string", "description": "ax_<n> id from any read of this window; use instead of role+label."],
                ]) { _, new in new },
                "required": ["target_pid", "target_window_id", "expected_state_token"],
            ]
        case "set_value":
            return [
                "type": "object",
                "properties": targeting.merging([
                    "role": ["type": "string"],
                    "label": ["type": "string"],
                    "element_id": ["type": "string", "description": "ax_<n> id from any read of this window; use instead of role+label."],
                    "value": ["type": "string"],
                    "submit_key": ["type": "string", "enum": ["ENTER", "TAB"]],
                    "allowed_risks": ["type": "array", "items": ["type": "string", "enum": ["delete", "send", "purchase", "close"]], "description": "When present, refuse a menu item whose title names a risk category not listed."],
                ]) { _, new in new },
                "required": ["target_pid", "target_window_id", "expected_state_token", "value"],
            ]
        case "menu_shortcut":
            return [
                "type": "object",
                "properties": targeting.merging([
                    "chord": ["type": "string", "description": "Modifiers MOD (Cmd), CTRL, ALT, SHIFT joined by + with one key, e.g. MOD+S or MOD+SHIFT+Z."],
                    "allowed_risks": ["type": "array", "items": ["type": "string", "enum": ["delete", "send", "purchase", "close"]], "description": "When present, refuse a menu item whose title names a risk category not listed."],
                ]) { _, new in new },
                "required": ["target_pid", "target_window_id", "expected_state_token", "chord"],
            ]
        case "right_click", "mouse_move":
            return [
                "type": "object",
                "properties": targeting.merging([
                    "coordinate": ["type": "array", "description": "[x,y] pixels relative to the latest screenshot.", "items": ["type": "number"]],
                ]) { _, new in new },
                "required": ["target_pid", "target_window_id", "expected_state_token", "coordinate"],
            ]
        case "scroll":
            return [
                "type": "object",
                "properties": targeting.merging([
                    "coordinate": ["type": "array", "description": "[x,y] pixels relative to the latest screenshot.", "items": ["type": "number"]],
                    "delta_x": ["type": "number"], "delta_y": ["type": "number"],
                ]) { _, new in new },
                "required": ["target_pid", "target_window_id", "expected_state_token", "coordinate", "delta_x", "delta_y"],
            ]
        case "key":
            return [
                "type": "object",
                "properties": targeting.merging([
                    "key": ["type": "string", "description": "One allowlisted single-character key or Return, Tab, Space, Delete, Escape, Left, Right, Up, Down."],
                    "modifiers": ["type": "array", "items": ["type": "string", "enum": ["command", "control", "option", "shift"]]],
                ]) { _, new in new },
                "required": ["target_pid", "target_window_id", "expected_state_token", "key"],
            ]
        case "restore_window":
            return [
                "type": "object",
                "properties": targeting,
                "required": ["target_pid", "target_window_id", "expected_state_token"],
            ]
        case "list_windows":
            return [
                "type": "object",
                "properties": ["bundle_id": ["type": "string"], "target_app": ["type": "string"]],
            ]
        case "run_steps":
            return [
                "type": "object",
                "properties": [
                    "steps": ["type": "array", "minItems": 1, "maxItems": maximumSteps, "items": [
                        "type": "object", "properties": ["tool": ["type": "string"], "arguments": ["type": "object"]], "required": ["tool"],
                    ]],
                    "observe": ["type": "object", "description": "Arguments for one get_ui_tree read after the steps: target_pid, target_window_id, and optionally query and max_elements."],
                ],
                "required": ["steps"],
            ]
        case "jev_decide":
            return [
                "type": "object",
                "properties": targeting.merging([
                    "browser": ["type": "boolean", "default": false, "description": "Look at the owned Chrome tab instead of a window. Proposes clicks only."],
                    "goal": ["type": "string", "description": "Original user goal; sanitized before sending to the decision model."],
                    "allowed_risks": ["type": "array", "items": ["type": "string", "enum": ["delete", "send", "purchase", "close"]], "description": "Risk categories of controls the goal explicitly authorizes; other risky controls are withheld."],
                    "min_confidence": ["type": "number", "description": "0-1; below this the model's answer returns NEEDS_AGENT."],
                    "min_margin": ["type": "number", "description": "0-1; minimum lead over the runner-up choice."],
                ]) { _, new in new },
                "required": ["goal"],
                "anyOf": [["properties": ["browser": ["const": true]], "required": ["browser"]], ["required": ["target_pid", "target_window_id"]]],
            ]
        case "run_subtask":
            return [
                "type": "object",
                "properties": [
                    "target_pid": ["type": "integer"],
                    "target_window_id": ["type": "integer"],
                    "browser": ["type": "boolean", "default": false, "description": "Work in the owned Chrome tab instead of a window."],
                    "url": ["type": "string", "description": "With browser: open this page first."],
                    "goal": ["type": "string", "description": "What to reach, in one sentence. Text in double quotes may be typed as it is."],
                    "verification": ["type": "array", "maxItems": Subtask.maximumCriteria, "items": ["type": "string"], "description": "Criteria that must all be visibly true before SUBTASK_COMPLETE; the goal itself when left out."],
                    "constraints": ["type": "array", "items": ["type": "string"]],
                    "inputs": ["type": "object", "description": "Named literal values (string, number or boolean) the loop may type; the model never invents text. Name each after its field: the model sees the names. Those neither typed nor used in another way are listed in inputs_not_typed."],
                    "max_actions": ["type": "integer", "minimum": 1, "description": "Action budget; default 30."],
                    "shortcuts": ["type": "object", "description": "Extra chords such as {\"MOD+S\": \"Save the document\"} mapped to a description.", "additionalProperties": ["type": "string"]],
                    "allowed_risks": ["type": "array", "items": ["type": "string", "enum": ["delete", "send", "purchase", "close"]]],
                    "secret_inputs": ["type": "array", "items": ["type": "string"], "description": "Keys of inputs whose values are typed but redacted from the model, results and logs. The model sees the key."],
                    "min_confidence": ["type": "number"],
                    "min_margin": ["type": "number"],
                    "dry_run": ["type": "boolean", "description": "Stop with DRY_RUN and planned_action after the first validated decision."],
                    "log_path": ["type": "string", "description": "Append one redacted JSONL line per decision."],
                ],
                "required": ["target_pid", "target_window_id", "goal"],
            ]
        case "wait_for":
            return [
                "type": "object",
                "properties": [
                    "browser": ["type": "boolean", "default": false, "description": "Wait on the owned Chrome tab instead of a window."],
                    "target_pid": ["type": "integer"], "target_window_id": ["type": "integer"],
                    "text": ["type": "string", "description": "This is shown; a|b for alternatives."],
                    "text_gone": ["type": "string", "description": "This is no longer shown, for example Loading."],
                    "title_contains": ["type": "string", "description": "With target_app, also waits for a window with this title to open."],
                    "url_contains": ["type": "string"],
                    "window_exists": ["type": "boolean", "description": "false waits for the window to close; with target_app and title_contains, the one with that title."],
                    "stable": ["type": "boolean", "description": "true waits until nothing changed for \(WaitFor.Stillness.seconds) s, for example an answer being written."],
                    "criteria": ["type": "array", "minItems": 1, "maxItems": 8, "items": ["type": "string", "maxLength": 200], "description": "Plain-language checks the decision model answers, for what no exact text tells."],
                    "timeout_seconds": ["type": "number", "minimum": 0, "maximum": WaitFor.maximumSeconds, "default": WaitFor.defaultSeconds],
                ],
            ]
        case "get_ui_tree":
            return [
                "type": "object",
                "properties": targeting.merging([
                    "ocr": ["type": "string", "enum": ["auto", "always", "never"]],
                    "query": ["type": "string", "description": "Case-insensitive substring of a role, title, description, value or identifier; a|b for alternatives. Keeps matching rows and their ancestors. When no row contains it, the decision model looks for the closest in meaning."],
                    "max_elements": ["type": "integer", "minimum": 1, "maximum": UITreeRows.maximumElements, "default": UITreeRows.defaultMaxElements],
                    "format": ["type": "string", "enum": ["rows", "json"], "default": "rows"],
                ]) { _, new in new },
                "required": ["target_pid", "target_window_id"],
            ]
        case "doctor", "cursor_position":
            return [
                "type": "object",
                "properties": targeting,
                "required": ["target_pid", "target_window_id"],
            ]
        default:
            return [
                "type": "object",
                "properties": targeting,
                "required": ["target_pid", "target_window_id"],
            ]
        }
    }

    /// A page answers DOM refs in a background tab far better than clicks in the Chrome window,
    /// so say so when the caller looks at Chrome and the extension is there to use.
    static func browserToolsHint(pid: Int32?, bundleID: (Int32) -> String? = { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier },
                                 extensionConnected: () -> Bool = { ChromeProfileConnection.hostListening() }) -> String? {
        guard let pid, bundleID(pid) == "com.google.Chrome", extensionConnected() else { return nil }
        return "hint: the mac-use Chrome extension is connected. For web pages use browser_open and the browser_* tools (own background tab, DOM refs); use this window only for Chrome's own controls."
    }

    private static func targetPID(from arguments: [String: Any]) -> Int32? {
        ComputerUseNativeHostBackend.exactInt32(arguments["target_pid"])
    }

    private func reply(id: Any?, result: [String: Any]) -> String? {
        encode(["jsonrpc": "2.0", "id": id ?? NSNull(), "result": result])
    }

    private func errorReply(id: Any?, code: Int, message: String) -> String? {
        encode(["jsonrpc": "2.0", "id": id ?? NSNull(), "error": ["code": code, "message": message]])
    }

    private func encode(_ object: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: []),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return text
    }
}
