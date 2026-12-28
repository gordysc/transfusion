import SwiftUI
import AppKit

let classicSchemes = ["ftp", "ftps", "ftpsi", "http", "https"]

struct Saved: Codable, Equatable {
    var name: String? = nil
    var scheme: String? = nil
    let host, username, identity, known_hosts: String
    let password_mode: Bool
    let s3: Bool?
    let provider, account, project: String?
    let profile, aws_region, endpoint_url: String?
    var kind: String {
        let key = (s3 == true ? provider : scheme) ?? ""
        return key.isEmpty ? (s3 == true ? "s3" : "sftp") : key
    }
    var label: String {
        if let name, !name.isEmpty { return name }
        return [kind, host, username, profile ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    func place(saved: Bool = true) throws -> Place {
        var place = try connection()
        if saved && password_mode && s3 != true {
            place.savedFolder = place.path
            place.savedName = name
        }
        return place
    }

    private func connection() throws -> Place {
        if s3 == true {
            let cloud = ["azure", "swift", "rackspace", "dropbox", "gdrive", "onedrive", "business", "box"].contains(provider ?? "")
            let prefix = cloud ? (provider ?? "") + "://" : "s3://"
            var args = [String]()
            for (key, v) in [
                ("--provider", cloud ? nil : provider),
                ("--account", account),
                ("--project", project),
                ("--profile", profile),
                ("--region", aws_region),
                ("--endpoint-url", endpoint_url),
            ] {
                if let v, !v.isEmpty { args += [key, v] }
            }
            return try Place.parse(host.hasPrefix(prefix) ? host : prefix + host, flags: args)
        }
        if let scheme, classicSchemes.contains(scheme) {
            return try Place.parse(scheme + "://" + (username.isEmpty ? "" : username + "@") + host)
        }
        var args = password_mode ? ["--password"] : []
        if !identity.isEmpty, !password_mode { args += ["-i", identity] }
        if !known_hosts.isEmpty { args += ["--known-hosts", known_hosts] }
        let server = host.hasPrefix("sftp://") ? String(host.dropFirst(7)) : host
        return try Place.parse("sftp://" + (username.isEmpty ? "" : username + "@") + server, flags: args)
    }
}

final class PaneModel: ObservableObject, Identifiable {
    let id = UUID()
    @Published var place: Place
    @Published var address: String
    @Published var entries = [Item]()
    @Published var selection = Set<String>()
    @Published var error = ""
    @Published var loading = false
    @Published var query = ""
    @Published var showHidden = false
    var revision = 0
    var history = [Place]()
    var initialized = false
    var token = UUID()
    var selected: [Item] { entries.filter { selection.contains($0.id) } }
    let remoteOnly: Bool
    var disconnected: Bool { remoteOnly && place.local }
    init(remoteOnly: Bool = false) {
        self.remoteOnly = remoteOnly
        let home = Place(path: fm.homeDirectoryForCurrentUser.path)
        place = home
        address = remoteOnly ? "" : home.address
    }
    func load(_ p: Place, back: Bool = false) {
        guard !remoteOnly || !p.local else {
            error = "Enter a remote URL. Choose Mac folders in the left pane."
            return
        }
        let current = UUID()
        initialized = true; token = current; loading = true; error = ""
        DispatchQueue.global().async {
            let result = Result { try p.list().filter { !$0.link } }
            DispatchQueue.main.async {
                guard self.token == current else { return }
                self.loading = false
                switch result {
                case let .success(list):
                    if back { _ = self.history.popLast() }
                    else if !self.disconnected && p != self.place { self.history.append(self.place) }
                    if self.place == p { self.selection.formIntersection(list.map(\.id)) }
                    else { self.selection = []; self.query = "" }
                    self.place = p; self.address = p.address; self.entries = list
                case let .failure(e): self.error = e.localizedDescription
                }
            }
        }
    }

    func home() {
        let home = Place(path: fm.homeDirectoryForCurrentUser.path)
        if !remoteOnly { load(home); return }
        token = UUID()
        loading = false
        history = []
        entries = []
        selection = []
        query = ""
        error = ""
        address = ""
        place = home
    }

    func go() {
        do {
            let p = try Place.parse(address)
            if p.root == place.root { var next = place; next.path = p.path; load(next) }
            else { load(p) }
        } catch { self.error = error.localizedDescription }
    }

    func dev() {
        do {
            var dir = binary.deletingLastPathComponent()
            if dir
                .lastPathComponent ==
                "MacOS"
            {
                dir = dir.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            }
            let base = dir.appendingPathComponent(".dev/sftp")
            let known = base.appendingPathComponent("known_hosts")
            let fields = try String(contentsOf: known, encoding: .utf8).split(separator: " ")
            guard let host = fields.first, host.hasPrefix("[127.0.0.1]:"),
                  let port = UInt16(host.dropFirst(12)) else { throw Problem("Run make sftp/up first.") }
            try load(Place.parse(
                "sftp://dev@127.0.0.1:\(port)/~",
                flags: ["-i", base.appendingPathComponent("id_ed25519").path, "--known-hosts", known.path]
            ))
        } catch { self.error = error.localizedDescription }
    }
}

struct Pair: Identifiable {
    let id = UUID()
    let left = PaneModel()
    let right = PaneModel(remoteOnly: true)
}

struct Edit: Codable, Identifiable {
    var id = UUID()
    var source: Place
    var baseline: String
    var saved: String
    var savedStat: String?
    var url: URL { support.appendingPathComponent("Edits/\(id)/\(source.leaf)") }
    var manifest: URL { url.deletingLastPathComponent().appendingPathComponent(".tf-\(id).json") }
    func persist() throws { try JSONEncoder().encode(self).write(to: manifest, options: .atomic) }
    static func begin(_ p: Place) throws -> Edit {
        var edit = try Edit(source: p, baseline: p.fingerprint(), saved: "")
        try privateFolder(edit.url.deletingLastPathComponent())
        try p.read(to: edit.url)
        edit.saved = try digest(edit.url)
        edit.savedStat = try? localVersion(edit.url.path).etag
        guard try p.matches(edit.baseline) else { throw Problem("File changed while opening.") }
        try edit.persist()
        return edit
    }

    mutating func upload() throws {
        let copy = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: copy) }
        try fm.copyItem(at: url, to: copy)
        guard try source.matches(baseline)
        else { throw Problem("Remote file changed. Your local edit is preserved. Reveal it to compare.") }
        try source.write(from: copy)
        let copyVersion = try localVersion(copy.path)
        saved = try digest(copy)
        savedStat = try? localVersion(url.path).etag
        let remoteVersion = try source.version()
        if copyVersion.size <= chunk {
            let check = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            defer { try? fm.removeItem(at: check) }
            try source.read(to: check)
            guard try digest(check) == saved
            else { throw Problem("Remote edit could not be verified. Your working copy is preserved.") }
        } else {
            guard remoteVersion.size == copyVersion.size
            else { throw Problem("Remote edit could not be verified. Your working copy is preserved.") }
        }
        baseline = remoteVersion.etag
        try persist()
    }
}

final class Desk: ObservableObject {
    @Published var tabs = [Pair()]
    @Published var active = 0
    @Published var preview: Plan?
    @Published var busy = ""
    @Published var error = ""
    @Published var edits = [Edit]()
    @Published var changed = Set<UUID>()
    @Published private(set) var servers = [Saved]()
    private let serverFile = support.appendingPathComponent("servers.json")
    func save(_ updated: [Saved]) throws {
        let current = fm.fileExists(atPath: serverFile.path)
            ? try JSONDecoder().decode([Saved].self, from: Data(contentsOf: serverFile)) : []
        guard current == servers else { throw Problem("Saved servers changed. Reopen Transfusion.") }
        let retained = Set(updated.compactMap { try? $0.place().passwordAccount })
        for server in current where !updated.contains(server) {
            if let account = try? server.place().passwordAccount, !retained.contains(account) {
                try ServerPassword(account: account).remove()
            }
        }
        try JSONEncoder().encode(updated).write(to: serverFile, options: .atomic)
        servers = updated
    }

    let queue: QueueModel
    init(queue: QueueModel) {
        self.queue = queue
        if fm.fileExists(atPath: serverFile.path) {
            do { servers = try JSONDecoder().decode([Saved].self, from: Data(contentsOf: serverFile)) }
            catch { self.error = "Cannot read saved servers. Check servers.json." }
        }
        let args = CommandLine.arguments
        if args.contains("--docker") { tabs[0].right.dev() }
        if args.contains("--rustfs") { tabs[0].right.load(Place(root: "s3://transfusion", flags: ["--rustfs"])) }
        let root = support.appendingPathComponent("Edits")
        for dir in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            guard let id = UUID(uuidString: dir.lastPathComponent),
                  let data = try? Data(contentsOf: dir.appendingPathComponent(".tf-\(id).json")),
                  let edit = try? JSONDecoder().decode(Edit.self, from: data), edit.id == id else { continue }
            edits.append(edit)
        }
    }

    func perform<T>(_ label: String, _ work: @escaping () throws -> T, _ done: @escaping (T) -> Void) {
        guard busy.isEmpty else { return }
        busy = label; error = ""
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try work() }
            DispatchQueue.main.async {
                self.busy = ""
                do { try done(result.get()) } catch { self.error = error.localizedDescription }
            }
        }
    }

    func plan(_ a: PaneModel, _ b: PaneModel, _ mode: String, name: String? = nil) {
        let src = a.place, dst = b.place, items = a.selected
        perform("Comparing files and checking destinations…", {
            try Plan.build(src, dst, items: items, mode: mode, name: name)
        }) { plan in
            if mode == "Copy" { self.submitCopy(plan) }
            else { self.preview = plan }
        }
    }

    func submitCopy(_ plan: Plan) {
        guard !plan.changes.isEmpty else { return }
        guard plan.changes.allSatisfy({ $0.step == .copy || $0.step == .mkdir }) else {
            preview = plan
            return
        }
        do { try queue.start(plan.changes) }
        catch { self.error = error.localizedDescription }
    }

    static func droppedItems(for urls: [URL]) throws -> [(Place, Item)] {
        var names = Set<String>()
        var result = [(Place, Item)]()
        result.reserveCapacity(urls.count)
        for url in urls {
            guard url.isFileURL else { throw Problem("Invalid or duplicate Finder selection.") }
            let name = url.lastPathComponent
            let src = Place(path: url.deletingLastPathComponent().path)
            guard names.insert(name).inserted,
                  let item = try src.localItem(named: name)
            else { throw Problem("Invalid or duplicate Finder selection.") }
            result.append((src, item))
        }
        return result
    }

    func drop(_ urls: [URL], to dest: Place) {
        guard !dest.local else { return }
        perform("Checking Finder items…", {
            var p = Plan(title: "Import from Finder")
            let existing = try dest.list(sorted: false)
            let existingByName = Dictionary(grouping: existing, by: \.name)
            for (src, item) in try Self.droppedItems(for: urls) {
                try p.compare(src, dest, items: [item], existing: existing, existingByName: existingByName)
            }
            return p
        }, submitCopy)
    }

    func edit(_ source: Place) {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.applicationBundle]
        panel.prompt = "Choose editor"
        guard panel.runModal() == .OK, let app = panel.url else { return }
        perform("Getting a working copy…", { try Edit.begin(source) }) { edit in
            self.edits.append(edit)
            NSWorkspace.shared.open([edit.url], withApplicationAt: app, configuration: .init()) { _, err in
                if let err { DispatchQueue.main.async { self.error = err.localizedDescription } }
            }
        }
    }

    func scan() {
        guard busy.isEmpty, !edits.isEmpty else { return }
        let current = edits
        DispatchQueue.global(qos: .utility).async {
            let ids = Set(current.filter { edit in
                if let savedStat = edit.savedStat, (try? localVersion(edit.url.path).etag) == savedStat {
                    return false
                }
                return (try? digest(edit.url)) != edit.saved
            }.map(\.id))
            DispatchQueue.main.async { self.changed = ids }
        }
    }
}
