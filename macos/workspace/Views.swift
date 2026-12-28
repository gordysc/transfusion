import Combine
import SwiftUI
import UniformTypeIdentifiers

let red = Color(red: 1, green: 0.26, blue: 0.35)
let panel = Color(white: 0.075)

struct Hand: ViewModifier {
    @State private var inside = false
    func body(content: Content) -> some View {
        content.onHover { over in
            if over != inside {
                inside = over
                if over { NSCursor.pointingHand.push() } else { NSCursor.pop() }
            }
        }.onDisappear { if inside { NSCursor.pop(); inside = false } }
    }
}

extension View { func hand() -> some View { modifier(Hand()) } }

private struct PaneActionsMenuContent: View {
    @Bindable var pane: PaneModel
    let other: PaneModel
    let desk: Desk
    let queue: QueueModel
    let ids: Set<String>
    @Binding var naming: String
    @Binding var name: String
    @Binding var permissions: Bool

    var body: some View {
        let singleItem = ids.count == 1 ? ids.first.flatMap { pane.item(for: $0) } : nil
        Button("New folder…") { name = ""; naming = "New folder" }
        if pane.place.local {
            Button("Show in Finder") {
                let items = pane.items(for: ids)
                if items.isEmpty { NSWorkspace.shared.open(pane.place.url) }
                else { NSWorkspace.shared.activateFileViewerSelecting(items.map { pane.place.url.appendingPathComponent($0.name) }) }
            }
        } else if pane.place.root.hasPrefix("sftp://") {
            Button("Permissions…") { pane.selection = ids; permissions = true }
                .disabled(!pane.hasEditable(in: ids) || queue.running)
        }
        Button("Sync to opposite pane…") { desk.plan(pane, other, "Sync") }
        Button("Move to opposite pane…") { pane.selection = ids; desk.plan(pane, other, "Move") }
            .disabled(ids.isEmpty)
        ForEach(["Rename", "Duplicate"], id: \.self) { action in
            Button(action + "…") {
                pane.selection = ids
                naming = action
                name = (action == "Duplicate" ? "Copy of " : "") + (singleItem?.name ?? "")
            }.disabled(singleItem == nil)
        }
        Button("Edit in…") {
            if let item = singleItem, let p = try? pane.place.child(item.name) { desk.edit(p) }
        }.disabled(pane.place.local || singleItem == nil || singleItem?.folder == true)
        Button("Delete…", role: .destructive) { pane.selection = ids; desk.plan(pane, other, "Delete") }
            .disabled(ids.isEmpty)
        Divider()
        Toggle("Show hidden files", isOn: $pane.showHidden)
    }
}

private struct PaneAddressView: View {
    @Bindable var pane: PaneModel

    var body: some View {
        HStack {
            TextField(pane.remoteOnly ? "Remote URL" : "Local path or remote URL", text: $pane.address)
                .onSubmit { pane.go() }
            Button("Go") { pane.go() }.hand()
        }
    }
}

private struct PaneHeaderView: View {
    @Bindable var pane: PaneModel
    let other: PaneModel
    let desk: Desk
    let queue: QueueModel
    @Binding var naming: String
    @Binding var name: String
    @Binding var connecting: Bool
    @Binding var permissions: Bool

    private func sortButton(_ size: Bool) -> some View {
        Button((size ? "Size" : "Name") + (size == pane.bySize ? (pane.descending ? " ↓" : " ↑") : "")) {
            pane.toggleSort(bySize: size)
        }.buttonStyle(.plain)
    }

    private var connection: some View {
        Menu {
            Button("New connection…") { connecting = true }
            if pane.remoteOnly {
                Button("Disconnect") { pane.home() }
            } else {
                Button("Mac home") { pane.home() }
                Button("Choose Mac folder…") {
                    let picker = NSOpenPanel()
                    picker.canChooseDirectories = true; picker.canChooseFiles = false
                    if picker.runModal() == .OK, let path = picker.url?.path { pane.load(Place(path: path)) }
                }
            }
            Button("Local Docker SFTP") { pane.dev() }
            Button("Local RustFS") { pane.load(Place(root: "s3://transfusion", flags: ["--rustfs"])) }
            Divider()
            ForEach(Array(desk.servers.enumerated()), id: \.offset) { _, server in
                Button(server.label) {
                    do { try pane.load(server.place()) } catch { pane.error = error.localizedDescription }
                }
            }
            if !desk.servers.isEmpty {
                Menu("Remove saved server") {
                    ForEach(Array(desk.servers.enumerated()), id: \.offset) { index, server in
                        Button(server.label) {
                            var next = desk.servers
                            next.remove(at: index)
                            do { try desk.save(next) } catch { pane.error = error.localizedDescription }
                        }
                    }
                }
            }
        } label: { Label(pane.place.title, systemImage: pane.place.local ? "desktopcomputer" : "server.rack") }
            .frame(maxWidth: 200).hand()
    }

    var body: some View {
        HStack {
            connection
            Button("Connect…") { connecting = true }.hand()
            Spacer()
            Button { if let p = pane.history.last { pane.load(p, back: true) } } label: {
                Image(systemName: "arrow.left")
            }.disabled(pane.history.isEmpty)
            Button { pane.load(pane.place.parent) } label: { Image(systemName: "arrow.up") }
            Button { pane.load(pane.place) } label: { Image(systemName: "arrow.clockwise") }
            Menu("Actions") {
                PaneActionsMenuContent(
                    pane: pane,
                    other: other,
                    desk: desk,
                    queue: queue,
                    ids: pane.selection,
                    naming: $naming,
                    name: $name,
                    permissions: $permissions
                )
            }
            .fixedSize().hand().disabled(pane.loading || other.loading || queue.paused)
        }
        PaneAddressView(pane: pane)
        TextField("Filter this folder", text: $pane.query)
            .onChange(of: pane.query) { if !pane.selection.isEmpty { pane.selection.removeAll() } }
            .onChange(of: pane.showHidden) { if !pane.selection.isEmpty { pane.selection.removeAll() } }
        if !pane.place.local {
            Text("Drop Finder files here · drag the share icon to export").font(.caption)
                .foregroundStyle(.secondary)
        }
        if !pane.error.isEmpty {
            Text(pane.error).foregroundStyle(red).textSelection(.enabled).lineLimit(4)
        }
        HStack {
            sortButton(false)
            Spacer()
            sortButton(true)
        }.foregroundStyle(.secondary)
    }
}

struct FileRowView: View, Equatable {
    let item: Item
    let place: Place
    let onOpenFolder: (Place) -> Void

    static func == (lhs: FileRowView, rhs: FileRowView) -> Bool {
        lhs.item == rhs.item && lhs.place == rhs.place
    }

    var body: some View {
        HStack {
            Image(systemName: item.folder ? "folder.fill" : "doc")
                .foregroundStyle(item.folder ? red : .secondary)
            Text(item.name).lineLimit(1).truncationMode(.middle)
            Spacer()
            if let mode = item.mode, !mode.isEmpty { Text(mode).foregroundStyle(.secondary) }
            if !place.local, let source = try? place.child(item.name) {
                ExportIcon(source: source, folder: item.folder).frame(width: 22, height: 20)
            }
            if item.folder {
                Button { if let p = try? place.child(item.name) { onOpenFolder(p) } } label: {
                    Image(systemName: "chevron.right")
                }.buttonStyle(.plain)
            } else {
                Text(item.formattedSize.isEmpty
                    ? ByteCountFormatter.string(fromByteCount: item.sizeInt, countStyle: .file)
                    : item.formattedSize)
                    .foregroundStyle(.secondary)
            }
        }.padding(.vertical, 4).contentShape(Rectangle()).hand()
            .simultaneousGesture(TapGesture(count: 2).onEnded {
                if item.folder, let p = try? place.child(item.name) { onOpenFolder(p) }
            })
    }
}

struct PaneListView: View {
    @Bindable var pane: PaneModel
    let other: PaneModel
    let desk: Desk
    let queue: QueueModel
    @Binding var targeted: Bool
    @Binding var naming: String
    @Binding var name: String
    @Binding var permissions: Bool

    var body: some View {
        let currentPlace = pane.place
        let openFolder: (Place) -> Void = { p in pane.load(p) }
        List(pane.visible, selection: $pane.selection) { item in
            FileRowView(item: item, place: currentPlace, onOpenFolder: openFolder)
                .equatable()
                // Let List own drag tracking. A nested .draggable can consume the
                // mouse-up on a slight movement and leave NSTableView tracking forever.
                .itemProvider {
                    guard currentPlace.local else { return nil }
                    let url = currentPlace.url.appendingPathComponent(item.name)
                    return NSItemProvider(object: url as NSURL)
                }
        }
        .id(pane.listIdentity)
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .contextMenu(forSelectionType: String.self) { ids in
            if !pane.loading && !other.loading && !queue.paused {
                PaneActionsMenuContent(
                    pane: pane,
                    other: other,
                    desk: desk,
                    queue: queue,
                    ids: ids,
                    naming: $naming,
                    name: $name,
                    permissions: $permissions
                )
            }
        }
        .overlay {
            if pane.loading { ProgressView() }
            else if !pane.hasEntries { Text("Empty folder").foregroundStyle(.secondary) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !pane.place.local, !urls.isEmpty, !queue.paused else { return false }
            desk.drop(urls, to: pane.place); return true
        } isTargeted: { targeted = !pane.place.local && $0 }
    }
}

private struct PaneFooterView: View {
    let pane: PaneModel
    let other: PaneModel
    let desk: Desk
    let queue: QueueModel
    let left: Bool

    private var copyLabel: String {
        let title = pane.place.local == other.place.local ? "Copy" : pane.place.local ? "Upload" : "Download"
        return left ? title + " →" : "← " + title
    }

    var body: some View {
        HStack {
            Text(pane.selection.isEmpty
                ? "\(pane.entries.count) items"
                : "\(pane.selection.count) selected")
                .foregroundStyle(.secondary)
            Spacer()
            Button("Sync…") { desk.plan(pane, other, "Sync") }.hand()
            Button(copyLabel) { desk.plan(pane, other, "Copy") }
                .buttonStyle(.borderedProminent).disabled(pane.selection.isEmpty).hand()
        }.disabled(queue.paused || pane.loading || other.loading)
    }
}

struct PaneView: View {
    let pane: PaneModel
    let other: PaneModel
    let desk: Desk
    let queue: QueueModel
    var left: Bool
    @State private var naming = ""
    @State private var name = ""
    @State private var targeted = false
    @State private var connecting = false
    @State private var permissions = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PaneHeaderView(
                pane: pane,
                other: other,
                desk: desk,
                queue: queue,
                naming: $naming,
                name: $name,
                connecting: $connecting,
                permissions: $permissions
            )
            PaneListView(
                pane: pane,
                other: other,
                desk: desk,
                queue: queue,
                targeted: $targeted,
                naming: $naming,
                name: $name,
                permissions: $permissions
            )
            PaneFooterView(pane: pane, other: other, desk: desk, queue: queue, left: left)
        }.padding(16).background(targeted ? red.opacity(0.15) : Color.black)
            .onChange(of: queue.revision, initial: true) {
                if !pane.initialized || pane.revision != queue.revision {
                    pane.revision = queue.revision
                    if !pane.loading { pane.load(pane.place) }
                }
            }
            .sheet(isPresented: $permissions) { PermissionSheet(pane: pane) }
            .sheet(isPresented: $connecting) { ConnectionForm(desk: desk, pane: pane) { connecting = false } }
            .alert(naming, isPresented: Binding(get: { !naming.isEmpty }, set: { if !$0 { naming = "" } })) {
                TextField("New name", text: $name)
                if naming == "New folder" {
                    Button("Create") {
                        do { try queue.start([Change(step: .mkdir, target: pane.place.child(name))]) }
                        catch { pane.error = error.localizedDescription }
                    }.disabled(name.isEmpty)
                } else {
                    Button("Preview") { desk.plan(pane, pane, naming, name: name) }
                }
                Button("Cancel", role: .cancel) {}
            }
    }
}

private struct PlanSummary {
    let route: String?
    let hasRelay: Bool
    let hasReplacements: Bool
    let hasConflicts: Bool

    init(_ plan: Plan) {
        var route: String?
        var hasRelay = false
        var hasReplacements = false
        var hasConflicts = false
        for c in plan.changes {
            if route == nil, let src = c.source {
                route = src.title + " → " + c.target.title
            }
            if c.relay { hasRelay = true }
            if c.step == .replace { hasReplacements = true }
            if c.step == .conflict { hasConflicts = true }
        }
        self.route = route
        self.hasRelay = hasRelay
        self.hasReplacements = hasReplacements
        self.hasConflicts = hasConflicts
    }
}

struct Preview: View {
    let plan: Plan
    let queue: QueueModel
    private let summary: PlanSummary
    @Environment(\.dismiss) var dismiss
    @State private var mirror = false
    @State private var error = ""
    @State private var skip = false

    init(plan: Plan, queue: QueueModel) {
        self.plan = plan
        self.queue = queue
        self.summary = PlanSummary(plan)
    }

    var approved: [Change] { plan.approved(mirror: mirror).filter { !skip || $0.step != .replace } }
    var body: some View {
        let changes = approved
        let deletions = changes.count(where: \.destructive)
        let deleteOnly = deletions > 0 && deletions == changes.count
        let action = deleteOnly ? (queue.running ? "Queue deletion" : "Delete permanently")
            : (queue.running ? "Queue " : "Apply ") + "\(changes.count) changes"
        VStack(alignment: .leading, spacing: 14) {
            Text(plan.title + " preview").font(.title2.bold())
            if let route = summary.route {
                Text(route).foregroundStyle(.secondary)
            }
            if summary.hasRelay { Text("Files pass through a private temporary folder on this Mac.") }
            if !plan.moving && summary.hasReplacements {
                Toggle("Skip existing files", isOn: $skip)
            }
            if plan.sync { Toggle("Delete unmatched destination items", isOn: $mirror).tint(red) }
            if !deleteOnly {
                Text("Includes hidden files and nested folders. Review all replacements.")
                    .foregroundStyle(.secondary)
            }
            if deletions > 0 {
                Text(deletions == 1 ? "1 item will be permanently deleted." : "\(deletions) items will be permanently deleted.")
                    .foregroundStyle(red)
            }
            List(plan.changes) { c in
                HStack {
                    Text(skip && c.step == .replace ? "Skip" : c.step == .keep ? (mirror ? "Delete" : "Keep") : c.step.rawValue)
                        .foregroundStyle(c.destructive || c
                            .step == .conflict || (mirror && c.step == .keep) ? red : Color.primary).frame(
                            width: 125,
                            alignment: .leading
                        )
                    Text(c.target.address).lineLimit(2).truncationMode(.middle).help(c.target.address)
                }
            }.overlay { if plan.changes.isEmpty { Text("Folders match") } }
            if summary.hasConflicts {
                Text("Resolve conflicting names or file types before continuing.").foregroundStyle(red)
            }
            if !error.isEmpty { Text(error).foregroundStyle(red) }
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }
                Spacer()
                Button(action) { apply(changes) }
                    .tint(deletions > 0 ? .red : nil)
                    .buttonStyle(.borderedProminent)
                    .disabled(changes.isEmpty || queue.paused)
            }
        }.padding(22).frame(width: 720, height: 480)
    }

    func apply(_ changes: [Change]) {
        do { try queue.start(changes); dismiss() } catch { self.error = error.localizedDescription }
    }
}

struct TabTitle: View {
    let left: PaneModel
    let right: PaneModel
    var body: some View { Text(right.disconnected ? "New connection" : left.place.title + " ⇄ " + right.place.title).lineLimit(1) }
}

struct TabContent: View {
    let left: PaneModel
    let right: PaneModel
    let desk: Desk
    let queue: QueueModel

    var body: some View {
        if right.disconnected {
            ConnectionStart(desk: desk, pane: right)
        } else {
            HStack(spacing: 1) {
                PaneView(pane: left, other: right, desk: desk, queue: queue, left: true)
                PaneView(pane: right, other: left, desk: desk, queue: queue, left: false)
            }.background(Color.gray.opacity(0.3))
        }
    }
}

private struct WorkspaceHeaderView: View {
    let desk: Desk

    var body: some View {
        HStack {
            Text("TRANSFUSION").font(.system(size: 17, weight: .heavy, design: .rounded))
                .foregroundStyle(red)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    ForEach(Array(desk.tabs.enumerated()), id: \.element.id) { index, tab in
                        Button { desk.active = index } label: { TabTitle(left: tab.left, right: tab.right) }
                            .tint(index == desk.active ? red : .gray).buttonStyle(.borderedProminent).hand()
                    }
                }
            }
            Button { desk.tabs.append(Pair()); desk.active = desk.tabs.count - 1 } label: {
                Image(systemName: "plus")
            }.keyboardShortcut("t").hand()
            Button {
                let old = desk.active
                desk.active = max(0, old - 1)
                desk.tabs.remove(at: old)
            } label: { Image(systemName: "xmark") }.disabled(desk.tabs.count == 1).hand()
        }.padding(12)
    }
}

private struct DeskStatusView: View {
    let desk: Desk

    var body: some View {
        if !desk.busy.isEmpty { HStack { ProgressView().controlSize(.small); Text(desk.busy) }.padding(8) }
        if !desk.error.isEmpty { Text(desk.error).foregroundStyle(red).textSelection(.enabled).padding(8) }
    }
}

private struct EditScanner: View {
    let desk: Desk
    let timer = Timer.publish(every: 3, on: .main, in: .common).autoconnect()

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onReceive(timer) { _ in desk.scan() }
    }
}

private struct DeskEditsView: View {
    let desk: Desk
    let queue: QueueModel

    var body: some View {
        if !desk.edits.isEmpty {
            ScrollView {
                ForEach(desk.edits) { edit in
                    HStack {
                        Text(edit.source.leaf); Spacer()
                        Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([edit.url]) }
                        Button("Upload saved changes") {
                            desk.perform(
                                "Checking remote version…",
                                { var e = edit; try e.upload(); return e }
                            ) { e in
                                if let i = desk.edits.firstIndex(where: { $0.id == e.id }) { desk.edits[i] = e }
                                desk.changed.remove(e.id); queue.revision += 1
                            }
                        }.disabled(!desk.changed.contains(edit.id) || queue.running)
                        Button("Close") {
                            if desk.changed.contains(edit.id) {
                                NSWorkspace.shared.activateFileViewerSelecting([edit.url])
                            }
                            try? fm.removeItem(at: edit.manifest)
                            desk.changed.remove(edit.id)
                            desk.edits.removeAll { $0.id == edit.id }
                        }.disabled(!desk.busy.isEmpty)
                    }
                }
            }.frame(maxHeight: 66).padding(8)
            EditScanner(desk: desk)
        }
    }
}

private struct TransferSectionView: View {
    let queue: QueueModel
    @State private var showTransferDetails = true

    var body: some View {
        HStack {
            Text("Transfers").bold()
            Text(queue.status).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
            Spacer()
            if queue.running { Button("Pause") { queue.pause() } }
            if queue.paused { Button("Resume") { queue.resume() } }
            if queue.running || queue.paused { Button("Cancel") { queue.cancel() } }
            if !queue.rowStates.isEmpty {
                Button(showTransferDetails ? "Hide Details" : "Show Details") {
                    showTransferDetails.toggle()
                }.hand()
            }
        }.padding(10)
        if showTransferDetails && !queue.rowStates.isEmpty {
            List(queue.rowStates) { row in
                TransferRow(row: row, queue: queue)
            }.frame(height: queue.multipleProgress ? 176 : 100)
        }
    }
}

struct Workspace: View {
    @Bindable var desk: Desk
    let queue: QueueModel
    var pair: Pair { desk.tabs[desk.active] }

    var body: some View {
        VStack(spacing: 0) {
            WorkspaceHeaderView(desk: desk)
            TabContent(left: pair.left, right: pair.right, desk: desk, queue: queue).id(pair.id)
            DeskStatusView(desk: desk)
            DeskEditsView(desk: desk, queue: queue)
            TransferSectionView(queue: queue)
        }.background(panel).tint(red).preferredColorScheme(.dark).font(.system(size: 13, design: .monospaced))
            .frame(minWidth: 960, minHeight: 620)
            .sheet(item: $desk.preview) { plan in Preview(plan: plan, queue: queue) }
    }
}
