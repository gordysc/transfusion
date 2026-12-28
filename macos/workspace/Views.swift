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

struct PaneView: View {
    @ObservedObject var pane: PaneModel
    @ObservedObject var other: PaneModel
    @ObservedObject var desk: Desk
    @ObservedObject var queue: QueueModel
    var left: Bool
    @State private var naming = ""
    @State private var name = ""
    @State private var targeted = false
    @State private var connecting = false

    @State private var permissions = false
    @State private var bySize = false
    @State private var descending = false

    var visible: [Item] {
        pane.entries.filter {
            (pane.showHidden || !$0.name.hasPrefix(".")) &&
                (pane.query.isEmpty || $0.name.localizedCaseInsensitiveContains(pane.query))
        }.sorted { a, b in
            if a.folder != b.folder { return a.folder }
            let x = Int(a.size) ?? 0, y = Int(b.size) ?? 0
            if bySize && x != y { return descending ? x > y : x < y }
            return a.name.localizedStandardCompare(b.name) == (descending ? .orderedDescending : .orderedAscending)
        }
    }

    func sortButton(_ size: Bool) -> some View {
        Button((size ? "Size" : "Name") + (size == bySize ? (descending ? " ↓" : " ↑") : "")) {
            descending = size == bySize && !descending
            bySize = size
        }.buttonStyle(.plain)
    }

    var connection: some View {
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

    var copyLabel: String {
        let title = pane.place.local == other.place.local ? "Copy" : pane.place.local ? "Upload" : "Download"
        return left ? title + " →" : "← " + title
    }

    var controls: some View {
        HStack {
            connection
            Button("Connect…") { connecting = true }.hand()
            Spacer()
            Button { if let p = pane.history.last { pane.load(p, back: true) } } label: {
                Image(systemName: "arrow.left")
            }.disabled(pane.history.isEmpty)
            Button { pane.load(pane.place.parent) } label: { Image(systemName: "arrow.up") }
            Button { pane.load(pane.place) } label: { Image(systemName: "arrow.clockwise") }
            Menu("Actions") { actions(pane.selection) }
                .fixedSize().hand().disabled(pane.loading || other.loading || queue.paused)
        }
    }

    @ViewBuilder func actions(_ ids: Set<String>) -> some View {
        let items = pane.entries.filter { ids.contains($0.id) }
        Button("New folder…") { name = ""; naming = "New folder" }
        if pane.place.local {
            Button("Show in Finder") {
                if items.isEmpty { NSWorkspace.shared.open(pane.place.url) }
                else { NSWorkspace.shared.activateFileViewerSelecting(items.map { pane.place.url.appendingPathComponent($0.name) }) }
            }
        } else if pane.place.root.hasPrefix("sftp://") {
            Button("Permissions…") { pane.selection = ids; permissions = true }
                .disabled(!items.contains(where: \.editable) || queue.running)
        }
        Button("Sync to opposite pane…") { desk.plan(pane, other, "Sync") }
        Button("Move to opposite pane…") { pane.selection = ids; desk.plan(pane, other, "Move") }
            .disabled(items.isEmpty)
        ForEach(["Rename", "Duplicate"], id: \.self) { action in
            Button(action + "…") {
                pane.selection = ids
                naming = action
                name = (action == "Duplicate" ? "Copy of " : "") + (items.first?.name ?? "")
            }.disabled(items.count != 1)
        }
        Button("Edit in…") {
            if let item = items.first, let p = try? pane.place.child(item.name) { desk.edit(p) }
        }.disabled(pane.place.local || items.count != 1 || items.first?.folder == true)
        Button("Delete…", role: .destructive) { pane.selection = ids; desk.plan(pane, other, "Delete") }
            .disabled(items.isEmpty)
        Divider()
        Toggle("Show hidden files", isOn: $pane.showHidden)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            controls
            HStack {
                TextField(pane.remoteOnly ? "Remote URL" : "Local path or remote URL", text: $pane.address).onSubmit { pane.go() }
                Button("Go") { pane.go() }.hand()
            }
            TextField("Filter this folder", text: $pane.query)
                .onChange(of: pane.query) { pane.selection.removeAll() }
            if !pane.place.local {
                Text("Drop Finder files here · drag the share icon to export").font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !pane.error
                .isEmpty { Text(pane.error).foregroundStyle(red).textSelection(.enabled).lineLimit(4) }
            HStack {
                sortButton(false)
                Spacer()
                sortButton(true)
            }.foregroundStyle(.secondary)
            List(selection: $pane.selection) {
                ForEach(visible) { item in row(item).tag(item.id) }
            }.listStyle(.plain).scrollContentBackground(.hidden)
                .contextMenu(forSelectionType: String.self) { ids in
                    if !pane.loading && !other.loading && !queue.paused { actions(ids) }
                }
                .overlay {
                    if pane.loading { ProgressView() }
                    else if pane.entries.isEmpty { Text("Empty folder").foregroundStyle(.secondary) }
                }
                .dropDestination(for: URL.self) { urls, _ in
                    guard !pane.place.local, !urls.isEmpty, !queue.paused else { return false }
                    desk.drop(urls, to: pane.place); return true
                } isTargeted: { targeted = !pane.place.local && $0 }
            HStack {
                Text(pane.selection
                    .isEmpty ? "\(pane.entries.count) items" : "\(pane.selection.count) selected")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Sync…") { desk.plan(pane, other, "Sync") }.hand()
                Button(copyLabel) { desk.plan(pane, other, "Copy") }
                    .buttonStyle(.borderedProminent).disabled(pane.selection.isEmpty).hand()
            }.disabled(queue.paused || pane.loading || other.loading)
        }.padding(16).background(targeted ? red.opacity(0.15) : Color.black)
            .onChange(of: queue.revision, initial: true) {
                if !pane.initialized || pane.revision != queue.revision {
                    pane.revision = queue.revision
                    if !pane.loading { pane.load(pane.place) }
                }
            }
            .onChange(of: pane.showHidden) { pane.selection.removeAll() }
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

    @ViewBuilder func row(_ item: Item) -> some View {
        let line = HStack {
            Image(systemName: item.folder ? "folder.fill" : "doc")
                .foregroundStyle(item.folder ? red : .secondary)
            Text(item.name).lineLimit(1).truncationMode(.middle)
            Spacer()
            if let mode = item.mode, !mode.isEmpty { Text(mode).foregroundStyle(.secondary) }
            if !pane.place.local, let source = try? pane.place.child(item.name) {
                ExportIcon(source: source, folder: item.folder).frame(width: 22, height: 20)
            }
            if item.folder {
                Button { if let p = try? pane.place.child(item.name) { pane.load(p) } } label: {
                    Image(systemName: "chevron.right")
                }.buttonStyle(.plain)
            } else {
                Text(ByteCountFormatter.string(fromByteCount: Int64(item.size) ?? 0, countStyle: .file))
                    .foregroundStyle(.secondary)
            }
        }.padding(.vertical, 4).contentShape(Rectangle()).hand()
            .simultaneousGesture(TapGesture(count: 2).onEnded {
                if item.folder, let p = try? pane.place.child(item.name) { pane.load(p) }
            })
        if pane.place.local {
            line.draggable(pane.place.url.appendingPathComponent(item.name))
        } else { line }
    }
}

struct Preview: View {
    let plan: Plan
    @ObservedObject var queue: QueueModel
    @Environment(\.dismiss) var dismiss
    @State private var mirror = false
    @State private var error = ""
    @State private var skip = false
    var approved: [Change] { plan.approved(mirror: mirror).filter { !skip || $0.step != .replace } }
    var body: some View {
        let changes = approved
        let deletions = changes.count(where: \.destructive)
        let deleteOnly = deletions > 0 && deletions == changes.count
        let action = deleteOnly ? (queue.running ? "Queue deletion" : "Delete permanently")
            : (queue.running ? "Queue " : "Apply ") + "\(changes.count) changes"
        VStack(alignment: .leading, spacing: 14) {
            Text(plan.title + " preview").font(.title2.bold())
            if let first = plan.changes.first(where: { $0.source != nil }), let src = first.source {
                Text(src.title + " → " + first.target.title).foregroundStyle(.secondary)
            }
            if plan.changes
                .contains(where: \.relay) { Text("Files pass through a private temporary folder on this Mac.") }
            if !plan.moving && plan.changes.contains(where: { $0.step == .replace }) {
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
            if plan
                .conflicts
            {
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
    @ObservedObject var left: PaneModel
    @ObservedObject var right: PaneModel
    var body: some View { Text(right.disconnected ? "New connection" : left.place.title + " ⇄ " + right.place.title).lineLimit(1) }
}

struct TabContent: View {
    let left: PaneModel
    @ObservedObject var right: PaneModel
    @ObservedObject var desk: Desk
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

struct Workspace: View {
    @ObservedObject var desk: Desk
    @ObservedObject var queue: QueueModel
    @State private var showTransferDetails = true
    let timer = Timer.publish(every: 3, on: .main, in: .common).autoconnect()
    var pair: Pair { desk.tabs[desk.active] }
    var body: some View {
        VStack(spacing: 0) {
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
                Button { let old = desk.active; desk.active = max(0, old - 1); desk.tabs.remove(at: old)
                } label: { Image(systemName: "xmark") }.disabled(desk.tabs.count == 1).hand()
            }.padding(12)
            TabContent(left: pair.left, right: pair.right, desk: desk, queue: queue).id(pair.id)
            if !desk.busy.isEmpty { HStack { ProgressView().controlSize(.small); Text(desk.busy) }.padding(8) }
            if !desk.error.isEmpty { Text(desk.error).foregroundStyle(red).textSelection(.enabled).padding(8) }
            if !desk.edits.isEmpty {
                ScrollView { ForEach(desk.edits) { edit in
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
                            if desk.changed
                                .contains(edit.id)
                            { NSWorkspace.shared.activateFileViewerSelecting([edit.url])
                            }
                            try? fm.removeItem(at: edit.manifest)
                            desk.edits.removeAll { $0.id == edit.id }
                        }.disabled(!desk.busy.isEmpty)
                    }
                } }.frame(maxHeight: 66).padding(8)
            }
            HStack {
                Text("Transfers").bold()
                Text(queue.status).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
                Spacer()
                if queue.running { Button("Pause") { queue.pause() } }
                if queue.paused { Button("Resume") { queue.resume() } }
                if queue.running || queue.paused { Button("Cancel") { queue.cancel() } }
                if !queue.rows.isEmpty {
                    Button(showTransferDetails ? "Hide Details" : "Show Details") {
                        showTransferDetails.toggle()
                    }.hand()
                }
            }.padding(10)
            if showTransferDetails && !queue.rows.isEmpty {
                List(queue.rows) { c in
                    TransferRow(change: c, progress: queue.progress[c.id],
                                status: queue.labels[c.id] ?? (queue.paused ? "Paused" : "Waiting"))
                }.frame(height: queue.progress.count > 1 ? 176 : 100)
            }
        }.background(panel).tint(red).preferredColorScheme(.dark).font(.system(size: 13, design: .monospaced))
            .frame(minWidth: 960, minHeight: 620)
            .sheet(item: $desk.preview) { plan in Preview(plan: plan, queue: queue) }
            .onReceive(timer) { _ in desk.scan() }
    }
}
