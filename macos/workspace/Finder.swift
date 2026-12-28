import SwiftUI
import UniformTypeIdentifiers

/// Finder chooses the final location. No remote read starts until it accepts a drop.
final class ExportPromise: NSObject, NSFilePromiseProviderDelegate {
    let source: Place
    let folder: Bool
    init(_ p: Place, _ folder: Bool) { source = p; self.folder = folder }
    func filePromiseProvider(_: NSFilePromiseProvider, fileNameForType _: String) -> String { source.leaf }
    func operationQueue(for _: NSFilePromiseProvider) -> OperationQueue { Self.queue }
    static let queue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 2
        return q
    }()

    func filePromiseProvider(
        _: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler done: @escaping (Error?) -> Void
    ) {
        do {
            guard !fm.fileExists(atPath: url.path)
            else { throw Problem("A file already exists at this location.") }
            if folder {
                let target = Place(path: url.deletingLastPathComponent().path)
                let plan = try Plan.build(
                    source.parent,
                    target,
                    items: [Item(name: source.leaf, folder: true, size: "")],
                    mode: "Copy",
                    name: url.lastPathComponent
                )
                guard !plan.conflicts else { throw Problem("Cannot safely export this folder.") }
                let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try privateFolder(dir)
                defer { try? fm.removeItem(at: dir) }
                try JSONEncoder().encode(Checkpoint(pending: plan.changes))
                    .write(to: dir.appendingPathComponent("queue.json"))
                try QueueModel(dir).execute()
            } else { try source.read(to: url) }
            done(nil)
        } catch { done(error) }
    }
}

final class ExportHandle: NSImageView, NSDraggingSource {
    var promise: ExportPromise?
    override func mouseDragged(with event: NSEvent) {
        guard let promise else { return }
        let provider = NSFilePromiseProvider(
            fileType: promise.folder ? UTType.folder.identifier : UTType.data.identifier,
            delegate: promise
        )
        provider.userInfo = promise
        let item = NSDraggingItem(pasteboardWriter: provider)
        item.setDraggingFrame(bounds, contents: image)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_: NSDraggingSession,
                         sourceOperationMaskFor _: NSDraggingContext) -> NSDragOperation { .copy }
}

struct ExportIcon: NSViewRepresentable {
    var source: Place
    var folder: Bool
    func makeNSView(context _: Context) -> ExportHandle {
        let view = ExportHandle()
        view.image = NSImage(
            systemSymbolName: "square.and.arrow.up",
            accessibilityDescription: "Drag to Finder"
        )
        view.toolTip = "Drag to Finder"
        return view
    }

    func updateNSView(_ view: ExportHandle, context _: Context) { view.promise = ExportPromise(source, folder) }
}
