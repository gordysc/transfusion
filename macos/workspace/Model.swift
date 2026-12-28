import AppKit
import Darwin
import Observation
import SwiftUI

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

struct PaneListIdentity: Hashable {
    let place: Place
    let bySize: Bool
    let descending: Bool
}

@Observable
final class PaneModel: Identifiable {
    let id = UUID()
    var place: Place {
        didSet {
            if place != oldValue && !suppressRebuild { updateListIdentity() }
        }
    }
    var address: String
    var entries = [Item]() {
        didSet {
            preparedCache = nil
            indexByID = nil
            let nextHasEntries = !entries.isEmpty
            if hasEntries != nextHasEntries { hasEntries = nextHasEntries }
            if !suppressRebuild { rebuildVisible() }
        }
    }
    private(set) var visible = [Item]()
    private(set) var hasEntries = false
    private(set) var listIdentity: PaneListIdentity
    var selection = Set<String>()
    var error = ""
    var loading = false
    var query = "" {
        didSet {
            if query != oldValue && !suppressRebuild { rebuildVisible() }
        }
    }
    var showHidden = false {
        didSet {
            if showHidden != oldValue && !suppressRebuild { rebuildVisible() }
        }
    }
    var bySize = false {
        didSet {
            if bySize != oldValue && !suppressRebuild {
                updateListIdentity()
                rebuildVisible()
            }
        }
    }
    var descending = false {
        didSet {
            if descending != oldValue && !suppressRebuild {
                updateListIdentity()
                rebuildVisible()
            }
        }
    }
    var history = [Place]()
    @ObservationIgnored var revision = 0
    @ObservationIgnored var initialized = false
    @ObservationIgnored var token = UUID()
    @ObservationIgnored private var suppressRebuild = false
    @ObservationIgnored private var preparedCache: [Item]?
    @ObservationIgnored private var indexByID: [String: Int]?

    var selected: [Item] { items(for: selection) }
    let remoteOnly: Bool
    var disconnected: Bool { remoteOnly && place.local }

    init(remoteOnly: Bool = false) {
        self.remoteOnly = remoteOnly
        let home = Place(path: fm.homeDirectoryForCurrentUser.path)
        place = home
        address = remoteOnly ? "" : home.address
        listIdentity = PaneListIdentity(place: home, bySize: false, descending: false)
    }

    private func updateListIdentity() {
        let next = PaneListIdentity(place: place, bySize: bySize, descending: descending)
        if listIdentity != next { listIdentity = next }
    }

    private func ensureIndex() -> [String: Int] {
        if let indexByID { return indexByID }
        var map = [String: Int](minimumCapacity: entries.count)
        for (i, item) in entries.enumerated() { map[item.id] = i }
        indexByID = map
        return map
    }

    func item(for id: String) -> Item? {
        guard !entries.isEmpty else { return nil }
        guard let idx = ensureIndex()[id], idx < entries.count else { return nil }
        return entries[idx]
    }

    func items(for ids: Set<String>) -> [Item] {
        guard !ids.isEmpty, !entries.isEmpty else { return [] }
        if ids.count == 1, let only = ids.first {
            return item(for: only).map { [$0] } ?? []
        }
        return entries.filter { ids.contains($0.id) }
    }

    func hasEditable(in ids: Set<String>) -> Bool {
        guard !ids.isEmpty, !entries.isEmpty else { return false }
        let index = ensureIndex()
        for id in ids {
            if let i = index[id], i < entries.count, entries[i].editable { return true }
        }
        return false
    }

    func toggleSort(bySize size: Bool) {
        let nextDescending = (size == bySize) && !descending
        let nextBySize = size
        if bySize == nextBySize && descending == nextDescending { return }
        suppressRebuild = true
        bySize = nextBySize
        descending = nextDescending
        suppressRebuild = false
        updateListIdentity()
        rebuildVisible()
    }

    private func rebuildVisible() {
        let base: [Item]
        if entries.count <= 1 || entries.first?.nameOrder != -1 {
            base = entries
        } else if let cached = preparedCache {
            base = cached
        } else {
            let prepared = Item.prepare(entries, alreadySorted: false, formatSizes: false)
            preparedCache = prepared
            base = prepared
        }

        var list: [Item]
        if showHidden && query.isEmpty {
            list = base
        } else {
            let show = showHidden
            let q = query
            list = base.filter {
                (show || !$0.name.hasPrefix(".")) &&
                    (q.isEmpty || $0.name.localizedCaseInsensitiveContains(q))
            }
        }

        if !bySize {
            if descending {
                let split = list.firstIndex { !$0.folder } ?? list.count
                list[..<split].reverse()
                list[split...].reverse()
            }
        } else {
            let desc = descending
            list.sort { a, b in
                if a.folder != b.folder { return a.folder }
                if a.sizeInt != b.sizeInt { return desc ? a.sizeInt > b.sizeInt : a.sizeInt < b.sizeInt }
                return desc ? a.nameOrder > b.nameOrder : a.nameOrder < b.nameOrder
            }
        }
        visible = list
    }

    func load(_ p: Place, back: Bool = false) {
        guard !remoteOnly || !p.local else {
            error = "Enter a remote URL. Choose Mac folders in the left pane."
            return
        }
        let current = UUID()
        initialized = true; token = current; loading = true; error = ""
        DispatchQueue.global().async {
            let result = Result {
                let raw = try p.list(sorted: false).filter { !$0.link }
                return Item.prepare(raw, alreadySorted: false, formatSizes: true)
            }
            DispatchQueue.main.async {
                guard self.token == current else { return }
                self.loading = false
                switch result {
                case let .success(list):
                    if back { _ = self.history.popLast() }
                    else if !self.disconnected && p != self.place { self.history.append(self.place) }
                    self.suppressRebuild = true
                    if self.place == p {
                        if !self.selection.isEmpty { self.selection.formIntersection(list.map(\.id)) }
                    } else {
                        if !self.selection.isEmpty { self.selection = [] }
                        if !self.query.isEmpty { self.query = "" }
                    }
                    self.place = p
                    self.address = p.address
                    self.suppressRebuild = false
                    self.updateListIdentity()
                    self.entries = list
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
        suppressRebuild = true
        if !selection.isEmpty { selection = [] }
        if !query.isEmpty { query = "" }
        error = ""
        address = ""
        place = home
        suppressRebuild = false
        updateListIdentity()
        entries = []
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
        var verified = remoteVersion.size == copyVersion.size
        if verified && source.s3 && isSinglePartETag(remoteVersion.etag) {
            verified = try md5ETag(copy) == remoteVersion.etag
        }
        guard verified
        else { throw Problem("Remote edit could not be verified. Your working copy is preserved.") }
        baseline = remoteVersion.etag
        try persist()
    }
}

struct FileStamp: Equatable {
    let size: Int64
    let mtimeSec: Int
    let mtimeNsec: Int
    let ctimeSec: Int
    let ctimeNsec: Int
    let inode: UInt64

    static func read(_ url: URL) -> FileStamp? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        return FileStamp(
            size: Int64(st.st_size),
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            ctimeSec: st.st_ctimespec.tv_sec,
            ctimeNsec: st.st_ctimespec.tv_nsec,
            inode: st.st_ino
        )
    }
}

private struct CachedEditScan {
    let stamp: FileStamp
    let saved: String
    let isChanged: Bool
}

@Observable
final class Desk {
    var tabs = [Pair()]
    var active = 0
    var preview: Plan?
    var busy = ""
    var error = ""
    var edits = [Edit]()
    var changed = Set<UUID>()
    private(set) var servers = [Saved]()
    @ObservationIgnored private let serverFile = support.appendingPathComponent("servers.json")
    @ObservationIgnored private var scanCache = [UUID: CachedEditScan]()
    @ObservationIgnored private var scanInFlight = false
    @ObservationIgnored private(set) var scanHashCount = 0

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
        guard busy.isEmpty else { return }
        guard !edits.isEmpty else {
            scanCache.removeAll()
            if !changed.isEmpty { changed.removeAll() }
            return
        }
        guard !scanInFlight else { return }
        scanInFlight = true
        let current = edits
        let cache = scanCache
        DispatchQueue.global(qos: .utility).async {
            var nextCache = [UUID: CachedEditScan](minimumCapacity: current.count)
            var ids = Set<UUID>()
            var hashes = 0
            for edit in current {
                let beforeStamp = FileStamp.read(edit.url)
                if let savedStat = edit.savedStat,
                   (try? localVersion(edit.url.path).etag) == savedStat {
                    if let stamp = beforeStamp {
                        nextCache[edit.id] = CachedEditScan(stamp: stamp, saved: edit.saved, isChanged: false)
                    }
                    continue
                }
                if let stamp = beforeStamp, let cached = cache[edit.id],
                   cached.stamp == stamp, cached.saved == edit.saved {
                    nextCache[edit.id] = cached
                    if cached.isChanged { ids.insert(edit.id) }
                    continue
                }
                hashes += 1
                let isChanged = (try? digest(edit.url)) != edit.saved
                if let stamp = beforeStamp, stamp == FileStamp.read(edit.url) {
                    nextCache[edit.id] = CachedEditScan(stamp: stamp, saved: edit.saved, isChanged: isChanged)
                }
                if isChanged { ids.insert(edit.id) }
            }
            DispatchQueue.main.async {
                self.scanInFlight = false
                self.scanCache = nextCache
                self.scanHashCount += hashes
                if self.changed != ids { self.changed = ids }
            }
        }
    }
}
