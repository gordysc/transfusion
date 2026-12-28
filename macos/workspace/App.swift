import SwiftUI

// Launch Services can deliver only the argument event on a cold launch.
// Request a normal reopen once if SwiftUI has not presented its scene.
final class LaunchDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            if Bundle.main.bundleURL.pathExtension == "app", !NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) {
                NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: .init())
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        closeAllClassicSessions()
        closeAllS3Sessions()
    }
}

@main
struct TransfusionApp: App {
    @NSApplicationDelegateAdaptor(LaunchDelegate.self) var delegate
    @State var desk: Desk
    init() {
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--askpass" {
            requestPassword(CommandLine.arguments[2])
        }
        do {
            if CommandLine.arguments.contains("--test-workspace") {
                try smokeTest()
                print("Workspace checks passed")
                exit(0)
            }
            let queue = try QueueModel(support.appendingPathComponent("Transfers"))
            try queue.claim()
            _desk = State(initialValue: Desk(queue: queue))
        } catch {
            if CommandLine.arguments.contains("--test-workspace") {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            } else { NSAlert(error: error).runModal() }
            exit(1)
        }
    }

    var body: some Scene {
        Window("Transfusion", id: "workspace") {
            Workspace(desk: desk, queue: desk.queue)
        }.defaultSize(width: 1180, height: 800)
    }
}
