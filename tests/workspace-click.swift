import SwiftUI

// Run in a separate process so a stuck AppKit tracking loop can time out.
@main
struct WorkspaceClickTest {
    @MainActor static func main() throws {
        let app = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 60, y: 60, width: 440, height: 300),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        let pane = PaneModel()
        let file = Item(name: "sample.txt", folder: false, size: "20")
        pane.entries = [file]
        let queue = try QueueModel(URL(fileURLWithPath: CommandLine.arguments[1]))
        window.contentView = NSHostingView(rootView: PaneListView(
            pane: pane, other: PaneModel(), desk: Desk(queue: queue), queue: queue,
            targeted: .constant(false), naming: .constant(""), name: .constant(""),
            permissions: .constant(false)
        ))
        app.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)

        DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
            print("FAIL File list blocked the main run loop after mouse-up")
            exit(1)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            // Deliver both movement and release even inside AppKit's tracking loop.
            func send(_ type: NSEvent.EventType, x: CGFloat, after delay: TimeInterval) {
                let number = window.windowNumber
                let timer = Timer(timeInterval: delay, repeats: false) { _ in
                    let event = NSEvent.mouseEvent(
                        with: type, location: NSPoint(x: x, y: 280), modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: number,
                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1
                    )!
                    NSApplication.shared.postEvent(event, atStart: false)
                }
                RunLoop.main.add(timer, forMode: .common)
            }
            send(.leftMouseDown, x: 65, after: 0.01)
            send(.leftMouseDragged, x: 67, after: 0.05)
            send(.leftMouseUp, x: 67, after: 0.11)
            RunLoop.main.perform(inModes: [.default]) {
                // Check on a later default-mode turn, after the click has finished.
                Timer.scheduledTimer(withTimeInterval: 0.7, repeats: false) { _ in
                    guard pane.selection == [file.id] else {
                        print("FAIL Click did not select the file")
                        exit(1)
                    }
                    print("File list click passed")
                    NSApplication.shared.terminate(nil)
                }
            }
        }
        app.run()
    }
}
