import Foundation

/// Runs the client's requests one at a time in the order they came, while the lines after them are
/// already read: a cancellation, or the client going away, has to reach a call that is still waiting.
public final class SerialRequests: @unchecked Sendable {
    /// Calls that go on until something happens. Nobody is left to use them once the client is gone.
    static let openEnded: Set<String> = ["wait_for", "run_subtask"]

    private let handle: @Sendable (String) async -> String?
    private let write: @Sendable (String) -> Void
    private let lock = NSLock()
    private var running: [String: (task: Task<Void, Never>, tool: String?)] = [:]
    private var last: Task<Void, Never>?

    public init(handle: @escaping @Sendable (String) async -> String?, write: @escaping @Sendable (String) -> Void) {
        self.handle = handle
        self.write = write
    }

    public func receive(_ line: String) {
        let message = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
        let params = message?["params"] as? [String: Any]
        if message?["method"] as? String == "notifications/cancelled" {
            guard let id = params?["requestId"] else { return }
            lock.withLock { running["\(id)"]?.task }?.cancel()
            return
        }
        let key = message?["id"].map { "\($0)" } ?? UUID().uuidString
        lock.withLock {
            let previous = last
            let task = Task { [self] in
                await previous?.value
                if !Task.isCancelled, let response = await handle(line), !Task.isCancelled { write(response) }
                lock.withLock { running[key] = nil }
            }
            running[key] = (task, params?["name"] as? String)
            last = task
        }
    }

    /// The client is gone: ends the open-ended calls and waits for the rest.
    public func finish() async {
        let (tasks, last) = lock.withLock { (Array(running.values), self.last) }
        for (task, tool) in tasks where tool.map(Self.openEnded.contains) == true { task.cancel() }
        await last?.value
    }
}
