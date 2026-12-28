import SwiftUI

@main
struct TransfusionWorkspace: App {
    @StateObject var desk: Desk
    init() {
        do {
            if CommandLine.arguments.contains("--test-workspace") {
                try smokeTest()
                print("Workspace checks passed")
                exit(0)
            }
            let queue = try QueueModel(support.appendingPathComponent("Transfers"))
            try queue.claim()
            _desk = StateObject(wrappedValue: Desk(queue: queue))
        } catch {
            if CommandLine.arguments.contains("--test-workspace") {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            } else { NSAlert(error: error).runModal() }
            exit(1)
        }
    }

    var body: some Scene {
        Window("Transfusion · Workspace", id: "workspace") {
            Workspace(desk: desk, queue: desk.queue)
        }.defaultSize(width: 1180, height: 800)
    }
}
