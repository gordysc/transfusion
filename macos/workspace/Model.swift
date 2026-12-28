import SwiftUI
import AppKit

struct Saved: Decodable {
    let host, username, identity, known_hosts: String
    let password_mode: Bool
    let s3: Bool?
    let provider, account, project: String?
    let profile, aws_region, endpoint_url: String?
    func place() throws -> Place {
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
    var history = [Place]()
    var initialized = false
    var token = UUID()
    var selected: [Item] { entries.filter { selection.contains($0.id) } }
    init(_ p: Place) { place = p; address = p.address }
    func load(_ p: Place, back: Bool = false) {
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
                    else if p != self.place { self.history.append(self.place) }
                    self.place = p; self.address = p.address; self.selection = []
                    self.entries = list; self.query = ""
                case let .failure(e): self.error = e.localizedDescription
                }
            }
        }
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
                  let port = UInt16(host.dropFirst(12)) else { throw Problem("Run make docker/up first.") }
            try load(Place.parse(
                "sftp://dev@127.0.0.1:\(port)/~",
                flags: ["-i", base.appendingPathComponent("id_ed25519").path, "--known-hosts", known.path]
            ))
        } catch { self.error = error.localizedDescription }
    }
}

struct Pair: Identifiable {
    let id = UUID()
    let left = PaneModel(Place(path: fm.homeDirectoryForCurrentUser.path))
    let right = PaneModel(Place(path: fm.homeDirectoryForCurrentUser.path))
}

struct Edit: Codable, Identifiable {
    var id = UUID()
    var source: Place
    var baseline: String
    var saved: String
    var url: URL { support.appendingPathComponent("Edits/\(id)/\(source.leaf)") }
    var manifest: URL { url.deletingLastPathComponent().appendingPathComponent(".tf-\(id).json") }
    func persist() throws { try JSONEncoder().encode(self).write(to: manifest, options: .atomic) }
    static func begin(_ p: Place) throws -> Edit {
        var edit = try Edit(source: p, baseline: p.fingerprint(), saved: "")
        try privateFolder(edit.url.deletingLastPathComponent())
        try p.read(to: edit.url)
        edit.saved = try digest(edit.url)
        guard try p.fingerprint() == edit.baseline else { throw Problem("File changed while opening.") }
        try edit.persist()
        return edit
    }

    mutating func upload() throws {
        let copy = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: copy) }
        try fm.copyItem(at: url, to: copy)
        guard try source.fingerprint() == baseline
        else { throw Problem("Remote file changed. Your local edit is preserved. Reveal it to compare.") }
        try source.write(from: copy)
        saved = try digest(copy)
        let check = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: check) }
        let stamp = try source.fingerprint()
        try source.read(to: check)
        guard try digest(check) == saved
        else { throw Problem("Remote edit could not be verified. Your working copy is preserved.") }
        baseline = stamp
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
    let queue: QueueModel
    init(queue: QueueModel) {
        self.queue = queue
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--folders"), args.count > i + 1 {
            tabs[0].left.load(Place(path: args[i + 1]))
            if args.count > i + 2, let p = try? Place.parse(args[i + 2], flags: Array(args.dropFirst(i + 3))) {
                tabs[0].right.load(p)
            }
        }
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
        }) { self.preview = $0 }
    }

    func drop(_ urls: [URL], to dest: Place) {
        perform("Checking Finder items…", {
            var p = Plan(title: "Import from Finder")
            let existing = try dest.list()
            var names = Set<String>()
            for url in urls {
                let src = Place(path: url.deletingLastPathComponent().path)
                guard url.isFileURL, names.insert(url.lastPathComponent).inserted,
                      let item = try src.list().first(where: { $0.name == url.lastPathComponent })
                else { throw Problem("Invalid or duplicate Finder selection.") }
                try p.compare(src, dest, items: [item], existing: existing)
            }
            return p
        }) { self.preview = $0 }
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
            let ids = Set(current.filter { (try? digest($0.url)) != $0.saved }.map(\.id))
            DispatchQueue.main.async { self.changed = ids }
        }
    }
}
