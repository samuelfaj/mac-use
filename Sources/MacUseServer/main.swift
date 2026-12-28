import ApplicationServices
import Foundation
import MacUse

@main
struct MacUseServer {
    static func main() {
        let args = CommandLine.arguments
        if args.count > 1 {
            do {
                switch args[1] {
                case ChromeProfileConnection.hostArgument:
                    guard args.count == 3 else { throw NSError(domain: "mac-use", code: 1, userInfo: [NSLocalizedDescriptionKey: "Chrome origin required"]) }
                    try ChromeProfileConnection.runHost(origin: args[2])
                case "install-chrome-host":
                    guard args.count == 3 else { throw NSError(domain: "mac-use", code: 1, userInfo: [NSLocalizedDescriptionKey: "Chrome extension ID required"]) }
                    try ChromeProfileConnection.install(executable: URL(fileURLWithPath: args[0]).standardizedFileURL.path, extensionID: args[2])
                    FileHandle.standardError.write(Data("Chrome native host registered. Click the mac-use extension icon to connect.\n".utf8))
                default:
                    throw NSError(domain: "mac-use", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unknown command"])
                }
            } catch {
                FileHandle.standardError.write(Data("mac-use: \(error.localizedDescription)\n".utf8))
                exit(1)
            }
            return
        }
        let handler = ManagedComputerUseMCP()
        // A hung app holds each Accessibility call for 6 s by default; cap it at 2 s.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 2)
        // Warm the activity tap and decision connection off the stdin path.
        DispatchQueue.global(qos: .utility).async {
            ComputerUseNativeHostBackend.NativePlatform.warmUpActivityMonitor()
        }
        TypeSafeJevTransport.prewarmConnection()
        Task.detached {
            let requests = SerialRequests(handle: { await handler.handle($0) },
                                          write: { FileHandle.standardOutput.write(Data(($0 + "\n").utf8)) })
            while let line = readLine() { requests.receive(line) }
            await requests.finish()
            await handler.closeBrowser()
            exit(0)
        }
        // Keep the main thread available for lazy AppKit overlays.
        RunLoop.main.add(Port(), forMode: .default)
        RunLoop.main.run()
    }
}
