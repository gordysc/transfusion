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
    @State private var showHidden = false
    var saved: [Saved] {
        guard let data = try? Data(contentsOf: support.appendingPathComponent("servers.json"))
        else { return [] }
        return (try? JSONDecoder().decode([Saved].self, from: data)) ?? []
    }

    var connection: some View {
        Menu {
            Button("Choose Mac folder…") {
                let picker = NSOpenPanel()
                picker.canChooseDirectories = true; picker.canChooseFiles = false
                if picker.runModal() == .OK, let path = picker.url?.path { pane.load(Place(path: path)) }
            }
            Button("Local Docker SFTP") { pane.dev() }
            Button("Local RustFS") { pane.load(Place(root: "s3://transfusion", flags: ["--rustfs"])) }
            Divider()
            ForEach(Array(saved.enumerated()), id: \.offset) { _, server in
                Button(server.host + "  " + (server.profile ?? server.username)) {
                    do { try pane.load(server.place()) } catch { pane.error = error.localizedDescription }
                }
            }
        } label: { Label(pane.place.title, systemImage: pane.place.local ? "desktopcomputer" : "server.rack") }
            .fixedSize().hand()
    }

    var controls: some View {
        HStack {
            connection
            Spacer()
            Button { if let p = pane.history.last { pane.load(p, back: true) } } label: {
                Image(systemName: "arrow.left")
            }.disabled(pane.history.isEmpty)
            Button { pane.load(pane.place.parent) } label: { Image(systemName: "arrow.up") }
            Button { pane.load(pane.place) } label: { Image(systemName: "arrow.clockwise") }
            Menu("Actions") {
                Button("Sync to opposite pane…") { desk.plan(pane, other, "Sync") }
                Button("Move to opposite pane…") { desk.plan(pane, other, "Move") }
                    .disabled(pane.selected.isEmpty)
                ForEach(["Rename", "Duplicate"], id: \.self) { action in
                    Button(action + "…") {
                        naming = action
                        name = (action == "Duplicate" ? "Copy of " : "") + (pane.selected.first?.name ?? "")
                    }.disabled(pane.selected.count != 1)
                }
                Button("Edit in…") {
                    if let item = pane.selected.first, let p = try? pane.place.child(item.name) { desk.edit(p) }
                }.disabled(pane.place.local || pane.selected.count != 1 || pane.selected.first?.folder == true)
                Button("Delete…", role: .destructive) { desk.plan(pane, other, "Delete") }
                    .disabled(pane.selected.isEmpty)
                Divider()
                Toggle("Show hidden files", isOn: $showHidden)
            }.fixedSize().hand().disabled(pane.loading || other.loading || queue.paused)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            controls
            HStack {
                TextField("Local path, sftp:// or s3://", text: $pane.address).onSubmit { pane.go() }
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
            List(selection: $pane.selection) {
                ForEach(pane.entries
                    .filter {
                        (showHidden || !$0.name.hasPrefix(".")) &&
                            (pane.query.isEmpty || $0.name.localizedCaseInsensitiveContains(pane.query))
                    }) { item in
                        row(item).tag(item.id)
                    }
            }.listStyle(.plain).scrollContentBackground(.hidden)
                .overlay {
                    if pane.loading { ProgressView() }
                    else if pane.entries.isEmpty { Text("Empty folder").foregroundStyle(.secondary) }
                }
                .dropDestination(for: URL.self) { urls, _ in
                    guard !urls.isEmpty, !queue.paused else { return false }
                    desk.drop(urls, to: pane.place); return true
                } isTargeted: { targeted = $0 }
            HStack {
                Text(pane.selection
                    .isEmpty ? "\(pane.entries.count) items" : "\(pane.selection.count) selected")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Sync…") { desk.plan(pane, other, "Sync") }.hand()
                Button(left ? "Copy →" : "← Copy") { desk.plan(pane, other, "Copy") }
                    .buttonStyle(.borderedProminent).disabled(pane.selection.isEmpty).hand()
            }.disabled(queue.paused || pane.loading || other.loading)
        }.padding(16).background(targeted ? red.opacity(0.15) : Color.black)
            .onAppear { if !pane.initialized { pane.load(pane.place) } }
            .onChange(of: queue.revision) { pane.load(pane.place) }
            .onChange(of: showHidden) { pane.selection.removeAll() }
            .alert(naming, isPresented: Binding(get: { !naming.isEmpty }, set: { if !$0 { naming = "" } })) {
                TextField("New name", text: $name)
                Button("Preview") { let action = naming; desk.plan(pane, pane, action, name: name) }
                Button("Cancel", role: .cancel) {}
            }
    }

    @ViewBuilder func row(_ item: Item) -> some View {
        let line = HStack {
            Image(systemName: item.folder ? "folder.fill" : "doc")
                .foregroundStyle(item.folder ? red : .secondary)
            Text(item.name).lineLimit(1).truncationMode(.middle)
            Spacer()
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
    @State private var confirm = false
    @State private var error = ""
    var approved: [Change] { plan.approved(mirror: mirror) }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(plan.title + " preview").font(.title2.bold())
            if let first = plan.changes.first(where: { $0.source != nil }), let src = first.source {
                Text(src.title + " → " + first.target.title).foregroundStyle(.secondary)
            }
            if plan.changes
                .contains(where: \.relay) { Text("Files pass through a private temporary folder on this Mac.") }
            if plan.sync { Toggle("Delete unmatched destination items", isOn: $mirror).tint(red) }
            Text("Includes hidden files and nested folders. Review all replacements.")
                .foregroundStyle(.secondary)
            List(plan.changes) { c in
                HStack {
                    Text(c.step == .keep ? (mirror ? "Delete" : "Keep") : c.step.rawValue)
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
                Button((queue.running ? "Queue " : "Apply ") + "\(approved.count) changes") {
                    if approved.contains(where: \.destructive) { confirm = true } else { apply() }
                }.buttonStyle(.borderedProminent).disabled(approved.isEmpty || queue.paused)
            }
        }.padding(22).frame(width: 720, height: 480)
            .confirmationDialog(
                "Permanently delete \(approved.filter(\.destructive).count) items?",
                isPresented: $confirm,
                titleVisibility: .visible
            ) {
                Button("Apply and delete", role: .destructive) { apply() }
            }
    }

    func apply() {
        do { try queue.start(approved); dismiss() } catch { self.error = error.localizedDescription }
    }
}

struct TabTitle: View {
    @ObservedObject var left: PaneModel
    @ObservedObject var right: PaneModel
    var body: some View { Text(left.place.title + " ⇄ " + right.place.title).lineLimit(1) }
}

struct Workspace: View {
    @ObservedObject var desk: Desk
    @ObservedObject var queue: QueueModel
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
            HStack(spacing: 1) {
                PaneView(pane: pair.left, other: pair.right, desk: desk, queue: queue, left: true)
                PaneView(pane: pair.right, other: pair.left, desk: desk, queue: queue, left: false)
            }.id(pair.id).background(Color.gray.opacity(0.3))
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
            }.padding(10)
            if !queue.rows.isEmpty {
                List(queue.rows) { c in
                    HStack {
                        Text(c.step.rawValue)
                        Text(c.target.address).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Text(queue.labels[c.id] ?? (queue.paused ? "Paused" : "Waiting"))
                            .foregroundStyle(.secondary)
                    }
                }.frame(height: 100)
            }
        }.background(panel).tint(red).preferredColorScheme(.dark).font(.system(size: 13, design: .monospaced))
            .frame(minWidth: 960, minHeight: 620)
            .sheet(item: $desk.preview) { plan in Preview(plan: plan, queue: queue) }
            .onReceive(timer) { _ in desk.scan() }
    }
}
