import ApplicationServices
import CryptoKit
import Foundation

/// What a caller was shown when it read a window: the AX element behind each `ax_<n>`, and the
/// size of the screenshot it was given. An action presents what it read; the element and the
/// scale are found here instead of being recomputed from a window that has moved on since.
final class NativeSnapshotStore: @unchecked Sendable {
    struct Identity: Equatable {
        var role: String?
        var title: String?
        var description: String?
        var identifier: String?
    }

    enum Resolution {
        case found(AXUIElement)
        /// The element is gone, or is no longer the control the caller read.
        case changed
        /// Nothing is held for that observation; the caller decides how strict to be.
        case unknown
    }

    static let shared = NativeSnapshotStore()
    static let snapshotsPerWindow = 8
    static let trackedWindows = 16

    /// The observation an element id belongs to, for the length of one tool call.
    @TaskLocal static var actionToken: String?

    private struct Snapshot {
        let digest: String
        let tree: String
        let elements: [AXUIElement]
        let identities: [Identity]
        /// Position in `elements` of the element shown as `ax_<n>`.
        let positions: [Int: Int]
    }

    private struct Key: Hashable {
        let element: AXUIElement
        static func == (lhs: Key, rhs: Key) -> Bool { CFEqual(lhs.element, rhs.element) }
        func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
    }

    private struct Window {
        var snapshots: [Snapshot] = []
        var tokens: [String: String] = [:]
        var delivered: String?
        var screenshot: (image: [Int], window: CGSize)?
        /// Whether the caller's latest read of this window was a screenshot; nil before any read.
        var readAsPicture: Bool?
        var numbers: [Key: Int] = [:]
        var owners: [Int: Key] = [:]
        var nextNumber = 0
    }

    private let lock = NSLock()
    private var windows: [ComputerUseNativeHostTarget: Window] = [:]
    private var recency: [ComputerUseNativeHostTarget] = []

    static func digest(_ tree: String) -> String {
        SHA256.hash(data: Data(tree.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func touch(_ target: ComputerUseNativeHostTarget) {
        recency.removeAll { $0 == target }
        recency.append(target)
        while recency.count > Self.trackedWindows { windows.removeValue(forKey: recency.removeFirst()) }
    }

    /// The `<n>` of `ax_<n>` for each element of a new read. An element keeps the number it was first
    /// shown with: a caller holds ids from earlier reads and sends them with the token of the latest
    /// result, so a number that moved to another control would press the wrong one.
    func numbers(target: ComputerUseNativeHostTarget, elements: [AXUIElement]) -> [Int] {
        lock.lock()
        defer { lock.unlock() }
        touch(target)
        var window = windows[target] ?? Window()
        var used = Set(elements.compactMap { window.numbers[Key(element: $0)] })
        let result = elements.map { element -> Int in
            let key = Key(element: element)
            if let number = window.numbers[key] { return number }
            while used.contains(window.nextNumber) { window.nextNumber = (window.nextNumber + 1) % NativeElementID.maximumNodes }
            let number = window.nextNumber
            if let gone = window.owners[number] { window.numbers[gone] = nil }
            window.owners[number] = key
            window.numbers[key] = number
            used.insert(number)
            window.nextNumber = (number + 1) % NativeElementID.maximumNodes
            return number
        }
        windows[target] = window
        return result
    }

    /// `numbers` are the ids the tree shows, from `numbers(target:elements:)`; their positions without it.
    func publish(target: ComputerUseNativeHostTarget, tree: String, elements: [AXUIElement], identities: [Identity], numbers: [Int]? = nil) {
        let digest = Self.digest(tree)
        let positions = Dictionary((numbers ?? Array(elements.indices)).enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        lock.lock()
        defer { lock.unlock() }
        touch(target)
        var window = windows[target] ?? Window()
        window.snapshots.removeAll { $0.digest == digest }
        window.snapshots.append(Snapshot(digest: digest, tree: tree, elements: elements, identities: identities, positions: positions))
        if window.snapshots.count > Self.snapshotsPerWindow { window.snapshots.removeFirst(window.snapshots.count - Self.snapshotsPerWindow) }
        let held = Set(window.snapshots.map(\.digest))
        window.tokens = window.tokens.filter { held.contains($0.value) }
        windows[target] = window
    }

    /// Ties the state token a caller receives to the tree it describes.
    func bind(token: String, tree: String, target: ComputerUseNativeHostTarget) {
        let digest = Self.digest(tree)
        lock.lock()
        defer { lock.unlock() }
        guard windows[target]?.snapshots.contains(where: { $0.digest == digest }) == true else { return }
        windows[target]?.tokens[token] = digest
    }

    /// The tree a caller last received; an id with no token refers to it.
    func deliver(token: String, target: ComputerUseNativeHostTarget) {
        lock.lock()
        defer { lock.unlock() }
        guard let digest = windows[target]?.tokens[token] else { return }
        windows[target]?.delivered = digest
        windows[target]?.readAsPicture = false
    }

    /// The tree a state token was given for, or without one the tree the caller last received.
    func tree(target: ComputerUseNativeHostTarget, token: String?) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let window = windows[target], let digest = token.map({ window.tokens[$0] }) ?? window.delivered else { return nil }
        return window.snapshots.first { $0.digest == digest }?.tree
    }

    /// Elements of the tree a caller last received, by the `<n>` of `ax_<n>`.
    func deliveredElements(target: ComputerUseNativeHostTarget) -> [Int: AXUIElement] {
        lock.lock()
        defer { lock.unlock() }
        guard let window = windows[target], let digest = window.delivered,
              let snapshot = window.snapshots.first(where: { $0.digest == digest }) else { return [:] }
        return snapshot.positions.mapValues { snapshot.elements[$0] }
    }

    /// Whether the caller last read this window as a screenshot; nil when it has not read it.
    func readAsPicture(target: ComputerUseNativeHostTarget) -> Bool? {
        lock.lock()
        defer { lock.unlock() }
        return windows[target]?.readAsPicture
    }

    func resolve(target: ComputerUseNativeHostTarget, index: Int, token: String?,
                 identity: (AXUIElement) -> Identity?) -> Resolution {
        lock.lock()
        let window = windows[target]
        lock.unlock()
        guard let window, let digest = token.map({ window.tokens[$0] }) ?? window.delivered,
              let snapshot = window.snapshots.first(where: { $0.digest == digest }) else { return .unknown }
        guard let position = snapshot.positions[index] else { return .changed }
        return identity(snapshot.elements[position]) == snapshot.identities[position] ? .found(snapshot.elements[position]) : .changed
    }

    func recordScreenshot(target: ComputerUseNativeHostTarget, imageSize: [Int], windowSize: CGSize) {
        lock.lock()
        defer { lock.unlock() }
        touch(target)
        var window = windows[target] ?? Window()
        window.screenshot = (imageSize, windowSize)
        window.readAsPicture = true
        windows[target] = window
    }

    /// Image pixels per window point of the last screenshot given for this window, while the
    /// window still has the size it had then.
    func screenshotPixelsPerPoint(target: ComputerUseNativeHostTarget, windowSize: CGSize) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        guard let shot = windows[target]?.screenshot, shot.image.count == 2, shot.window.width > 0,
              abs(shot.window.width - windowSize.width) < 1, abs(shot.window.height - windowSize.height) < 1 else { return nil }
        return Double(shot.image[0]) / Double(shot.window.width)
    }

    func reset() {
        lock.lock()
        windows.removeAll()
        recency.removeAll()
        lock.unlock()
    }
}
