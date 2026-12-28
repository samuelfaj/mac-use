import Foundation

/// Waits inside the server for something to be true of a window or of the owned Chrome tab. A caller
/// that sleeps and looks again spends a whole model round per look, and mostly sleeps too long.
enum WaitFor {
    static let defaultSeconds = 20.0
    /// Some clients give up on a tool call after 60 s.
    static let maximumSeconds = 50.0
    /// How long one look at the page may take. The extension serves one request at a time, so another session can hold it.
    static let lookSeconds = 4.0
    /// When the last question to the decision model has to be answered, so that the final look still fits into the 60 s.
    static let answerSeconds = maximumSeconds + lookSeconds
    static let conditions = ["text", "text_gone", "title_contains", "url_contains", "window_exists", "stable", "criteria"]

    struct Failure: Error, CustomStringConvertible { let description: String }

    /// What one look found missing. `ended` says why no later look can turn out better.
    struct Look { var unmet: [String]; var ended: String? }

    static func poll(seconds: Double, every pause: Double, stopped: () -> Bool,
                     look: () async throws -> Look) async throws -> (look: Look, milliseconds: Int) {
        let start = DispatchTime.now().uptimeNanoseconds
        func elapsed() -> Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000 }
        while true {
            var found = try await look()
            if Task.isCancelled { found.ended = "cancelled" } else if stopped() { found.ended = "stopped: the user pressed Esc twice" }
            if found.unmet.isEmpty || found.ended != nil || elapsed() + pause > seconds { return (found, Int(elapsed() * 1000)) }
            try? await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000))
        }
    }

    /// The time to wait, once every argument makes sense.
    static func seconds(_ arguments: [String: Any]) throws -> Double {
        guard conditions.contains(where: { arguments[$0] != nil }) else {
            throw Failure(description: "give at least one of: \(conditions.joined(separator: ", "))")
        }
        for key in ["text", "text_gone", "title_contains", "url_contains"] {
            guard let raw = arguments[key] else { continue }
            guard let text = raw as? String, !UITreeRows.needles(text).isEmpty else { throw Failure(description: "\(key) must be a nonempty string") }
        }
        for key in ["window_exists", "stable", "browser"] {
            guard let raw = arguments[key] else { continue }
            guard let flag = raw as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { throw Failure(description: "\(key) must be a boolean") }
        }
        let browser = arguments["browser"] as? Bool == true
        if browser, arguments["window_exists"] != nil { throw Failure(description: "window_exists needs a window, not the browser tab") }
        if !browser, arguments["url_contains"] != nil { throw Failure(description: "url_contains needs browser: true") }
        if arguments["window_exists"] as? Bool == false,
           let other = ["text", "text_gone", "stable", "criteria"].first(where: { arguments[$0] != nil }) ?? (arguments["target_window_id"] == nil ? nil : arguments["title_contains"].map { _ in "title_contains" }) {
            throw Failure(description: "window_exists: false waits for the window to close, so it cannot be combined with \(other)")
        }
        guard let raw = arguments["timeout_seconds"] else { return defaultSeconds }
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), (0...maximumSeconds).contains(number.doubleValue) else {
            throw Failure(description: "timeout_seconds must be 0 to \(Int(maximumSeconds))")
        }
        return number.doubleValue
    }

    /// The conditions on text, title and address that the page does not meet.
    static func unmet(rows: String, title: String, url: String, _ arguments: [String: Any]) -> [String] {
        let page = (title + "\n" + rows).lowercased()
        func shows(_ key: String) -> Bool? { (arguments[key] as? String).map { UITreeRows.needles($0).contains { page.contains($0) } } }
        var unmet: [String] = []
        if shows("text") == false { unmet.append("text") }
        if shows("text_gone") == true { unmet.append("text_gone") }
        if let wanted = arguments["title_contains"] as? String, !title.contains(wanted) { unmet.append("title_contains") }
        if let wanted = arguments["url_contains"] as? String, !url.contains(wanted) { unmet.append("url_contains") }
        return unmet
    }

    /// Whether what is shown has stopped changing: an answer done writing, a list done loading.
    final class Stillness {
        static let seconds = 1.5
        private var last: String?
        private var since = DispatchTime.now().uptimeNanoseconds

        func holds(_ shown: String) -> Bool {
            let now = DispatchTime.now().uptimeNanoseconds
            guard shown == last else { last = shown; since = now; return false }
            return Double(now - since) / 1_000_000_000 >= Self.seconds
        }
    }
}
