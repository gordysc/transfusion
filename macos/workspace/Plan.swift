import Foundation

enum Step: String,
    Codable
{ case mkdir = "New folder", copy = "Copy", replace = "Replace", move = "Move", delete = "Delete",
       rmdir = "Remove folder",
       conflict = "Conflict", keep = "Unmatched"
}

struct Change: Identifiable, Codable {
    var id = UUID()
    var batch: UUID?
    var step: Step
    var target: Place
    var source: Place?
    var before: String?
    var original: String?
    var size = 0
    var movedTo: Place?
    var verifiedCopy: String?
    var destructive: Bool { step == .delete || step == .rmdir }
    var direct: Bool {
        guard let source else { return false }
        if step == .move { return true }
        return !source.local && source.sameStore(target) && (source.s3 || before == nil)
    }

    var relay: Bool { guard let source else { return false }; return !source.local && !target.local && !direct }
}

/// Bounded concurrent work-stealing directory prefetcher with early cancellation.
/// Populates an immutable `[Place: [Item]]` cache so `Plan.compare()` and `Plan.remove()`
/// execute sequentially with bit-for-bit deterministic ordering and safety checks.
final class TreePrefetcher {
    private let cond = NSCondition()
    private var queue = [Place]()
    private var head = 0
    private var inFlight = 0
    private var spawnedWorkers = 0
    private var idleWorkers = 0
    private var visited = Set<Place>()
    private var results = [Place: [Item]]()
    private var activeProcesses = [ObjectIdentifier: Process]()
    private var failure: Error?
    private var cancelled = false
    private let maxWorkers: Int
    private let failOnLink: Bool
    private let shouldDescend: ((Place) -> Bool)?
    private let listFn: (Place, ((Process) -> Void)?) throws -> [Item]
    private(set) var listedCount = 0

    init(
        maxWorkers: Int = 8,
        failOnLink: Bool = false,
        shouldDescend: ((Place) -> Bool)? = nil,
        listFn: @escaping (Place, ((Process) -> Void)?) throws -> [Item] = { place, register in
            try place.list(sorted: false, register: register)
        }
    ) {
        self.maxWorkers = max(1, maxWorkers)
        self.failOnLink = failOnLink
        self.shouldDescend = shouldDescend
        self.listFn = listFn
    }

    func run(roots: [Place]) throws -> [Place: [Item]] {
        let group = DispatchGroup()
        cond.lock()
        for root in roots where visited.insert(root).inserted {
            queue.append(root)
        }
        guard !queue.isEmpty else {
            cond.unlock()
            return [:]
        }
        spawnLocked(group: group)
        cond.unlock()

        group.wait()
        if let failure { throw failure }
        return results
    }

    private func spawnLocked(group: DispatchGroup) {
        while !cancelled && spawnedWorkers < maxWorkers && (queue.count - head) > idleWorkers {
            spawnedWorkers += 1
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                self.workerLoop(group: group)
                group.leave()
            }
        }
    }

    private func workerLoop(group: DispatchGroup) {
        while true {
            let nextPlace: Place? = {
                cond.lock()
                defer { cond.unlock() }
                while true {
                    if cancelled { return nil }
                    if head < queue.count {
                        let p = queue[head]
                        head += 1
                        if head > 64 && head * 2 >= queue.count {
                            queue.removeFirst(head)
                            head = 0
                        }
                        inFlight += 1
                        return p
                    }
                    if inFlight == 0 { return nil }
                    idleWorkers += 1
                    cond.wait()
                    idleWorkers -= 1
                }
            }()
            guard let place = nextPlace else { return }

            var procKey: ObjectIdentifier?
            do {
                let items = try listFn(place) { proc in
                    let key = ObjectIdentifier(proc)
                    self.cond.lock()
                    if self.cancelled {
                        self.cond.unlock()
                        proc.terminate()
                        return
                    }
                    self.activeProcesses[key] = proc
                    procKey = key
                    self.cond.unlock()
                }
                var linkError: Error? = nil
                var children = [Place]()
                for item in items {
                    if item.link {
                        if failOnLink {
                            linkError = Problem("Cannot recursively remove a folder containing links.")
                            break
                        }
                        continue
                    }
                    if item.folder {
                        let child = try place.child(item.name)
                        if shouldDescend?(child) ?? true {
                            children.append(child)
                        }
                    }
                }

                cond.lock()
                if let k = procKey { activeProcesses.removeValue(forKey: k) }
                listedCount += 1
                inFlight -= 1
                if let linkError {
                    if failure == nil { failure = linkError }
                    cancelled = true
                    let procs = Array(activeProcesses.values)
                    activeProcesses.removeAll()
                    cond.broadcast()
                    cond.unlock()
                    for proc in procs { proc.terminate() }
                    return
                }
                if !cancelled {
                    results[place] = items
                    for child in children where visited.insert(child).inserted {
                        queue.append(child)
                    }
                    spawnLocked(group: group)
                }
                cond.broadcast()
                cond.unlock()
            } catch {
                cond.lock()
                if let k = procKey { activeProcesses.removeValue(forKey: k) }
                inFlight -= 1
                if failure == nil { failure = error }
                cancelled = true
                let procs = Array(activeProcesses.values)
                activeProcesses.removeAll()
                cond.broadcast()
                cond.unlock()
                for proc in procs { proc.terminate() }
                return
            }
        }
    }
}

struct Plan: Identifiable {
    let id = UUID()
    var changes = [Change]()
    var title: String
    var sync = false
    var moving = false
    var conflicts: Bool { changes.contains { $0.step == .conflict } }
    func approved(mirror: Bool) -> [Change] {
        guard !conflicts else { return [] }
        return changes.compactMap { item in
            var c = item
            if c.step == .keep {
                if !mirror { return nil }
                c.step = c.before == nil ? .rmdir : .delete
            }
            return c
        }
    }

    private static func cachedList(_ p: Place, cache: [Place: [Item]]) throws -> [Item] {
        if let items = cache[p] { return items }
        return try p.list(sorted: false)
    }

    private static func relativePath(of place: Place, under root: Place) -> String? {
        guard place.sameStore(root) else { return nil }
        if place.path == root.path { return "" }
        let prefix = root.path == "/" ? "/" : root.path + "/"
        guard place.path.hasPrefix(prefix) else { return nil }
        return String(place.path.dropFirst(prefix.count))
    }

    private static func materializeTree(_ tree: [String: [Item]], root: Place, into cache: inout [Place: [Item]]) -> Bool {
        var built = [Place: [Item]]()
        built.reserveCapacity(tree.count)
        for (rel, items) in tree {
            if rel.isEmpty {
                built[root] = items
            } else {
                var place = root
                for seg in rel.split(separator: "/") {
                    guard let next = try? place.child(String(seg)) else { return false }
                    place = next
                }
                built[place] = items
            }
        }
        for (k, v) in built { cache[k] = v }
        return true
    }

    private static func prefetchSubtrees(
        parent: Place,
        roots: [Place],
        failOnLink: Bool,
        maxWorkers: Int? = nil,
        shouldDescend: ((Place) -> Bool)? = nil
    ) throws -> [Place: [Item]] {
        guard !roots.isEmpty else { return [:] }
        // Keep SFTP concurrency at 8 (safely below OpenSSH default MaxSessions = 10).
        let workers = maxWorkers ?? 8

        if parent.supportsDeepList {
            var cache = [Place: [Item]]()
            if roots.count == 1 && roots[0] == parent {
                if let tree = parent.listTree(), materializeTree(tree, root: parent, into: &cache) {
                    return cache
                }
            } else if roots.count >= 4 {
                if let tree = parent.listTree(), materializeTree(tree, root: parent, into: &cache) {
                    let missing = roots.filter { cache[$0] == nil }
                    if missing.isEmpty { return cache }
                    let rest = try TreePrefetcher(
                        maxWorkers: workers,
                        failOnLink: failOnLink,
                        shouldDescend: shouldDescend
                    ).run(roots: missing)
                    for (k, v) in rest { cache[k] = v }
                    return cache
                }
            } else {
                // 1..3 selected folders: issue scoped deep listings in parallel.
                let lock = NSLock()
                var fallback = [Place]()
                let group = DispatchGroup()
                for root in roots {
                    group.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        defer { group.leave() }
                        if let tree = root.listTree() {
                            lock.withLock {
                                if !materializeTree(tree, root: root, into: &cache) {
                                    fallback.append(root)
                                }
                            }
                        } else {
                            lock.withLock { fallback.append(root) }
                        }
                    }
                }
                group.wait()
                if fallback.isEmpty { return cache }
                let rest = try TreePrefetcher(
                    maxWorkers: workers,
                    failOnLink: failOnLink,
                    shouldDescend: shouldDescend
                ).run(roots: fallback)
                for (k, v) in rest { cache[k] = v }
                return cache
            }
        }

        return try TreePrefetcher(
            maxWorkers: workers,
            failOnLink: failOnLink,
            shouldDescend: shouldDescend
        ).run(roots: roots)
    }

    mutating func remove(
        _ p: Place,
        folder: Bool,
        version: String? = nil,
        extra: Bool = false,
        cache: [Place: [Item]] = [:]
    ) throws {
        if folder {
            for entry in try Self.cachedList(p, cache: cache) {
                guard !entry.link else { throw Problem("Cannot recursively remove a folder containing links.") }
                try remove(p.child(entry.name), folder: entry.folder, version: entry.version, extra: extra, cache: cache)
            }
        }
        if folder && p.virtualFolders { return }
        let before: String? = if folder { nil }
            else if let version, !version.isEmpty { version }
            else { try p.fingerprint() }
        changes.append(Change(
            step: extra ? .keep : folder ? .rmdir : .delete,
            target: p,
            before: before
        ))
    }

    mutating func compare(
        _ source: Place,
        _ dest: Place,
        items: [Item],
        existing: [Item],
        rename: String? = nil,
        existingByName: [String: [Item]]? = nil,
        cache: [Place: [Item]] = [:]
    ) throws {
        var seen = Set<String>(), localNames = Set<String>()
        let byName = existingByName ?? Dictionary(grouping: existing, by: \.name)
        for item in items {
            let name = rename ?? item.name
            let a = try source.child(item.name), b = try dest.child(name)
            let matches = byName[name] ?? []
            guard !a.includes(b),
                  !b.includes(a) else { throw Problem("Choose separate source and destination folders.") }
            if dest.local, !localNames.insert(name.lowercased()).inserted {
                throw Problem("Two source names may map to the same local file.")
            }
            guard seen.insert(name).inserted, !item.link, matches.count <= 1, matches.first?.link != true,
                  matches.isEmpty || (matches[0].folder == item.folder && !moving && rename == nil)
            else {
                changes.append(Change(step: .conflict, target: b)); continue
            }
            if item.folder {
                let children = try Self.cachedList(a, cache: cache)
                if b.virtualFolders && children.isEmpty {
                    throw Problem("Swift cannot represent empty folders. Choose files or a populated folder.")
                }
                if matches.isEmpty && !b.virtualFolders { changes.append(Change(step: .mkdir, target: b)) }
                let nextExisting = matches.isEmpty ? [] : try Self.cachedList(b, cache: cache)
                try compare(a, b, items: children, existing: nextExisting, cache: cache)
                if moving && !a.virtualFolders { changes.append(Change(step: .rmdir, target: a)) }
            } else {
                let old: String? = if matches.isEmpty { nil }
                    else if let v = matches[0].version, !v.isEmpty { v }
                    else { try b.fingerprint() }
                let stamp: String = if let v = item.version, !v.isEmpty { v }
                    else { try a.fingerprint() }
                let fileSize = Int(item.size) ?? 0
                if sync, let old, matches[0].size == item.size {
                    if a.sameStore(b), stamp == old { continue }
                    if a.local && b.local, try filesEqual(a.url, b.url) { continue }
                    if (a.s3 && b.local) || (a.local && b.s3) {
                        let etag = a.s3 ? stamp : old
                        let localPlace = a.local ? a : b
                        if isSinglePartETag(etag) {
                            if try md5ETag(localPlace.url) == etag { continue }
                        } else if let srcDate = itemDate(item, place: a),
                                  let dstDate = itemDate(matches[0], place: b) {
                            let tol = max(srcDate.tolerance, dstDate.tolerance)
                            if dstDate.date.timeIntervalSince(srcDate.date) >= -tol { continue }
                        } else if fileSize <= chunk {
                            let localHash = try digest(localPlace.url)
                            let remote = a.s3 ? a : b
                            let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                            defer { try? fm.removeItem(at: tmp) }
                            try remote.read(to: tmp)
                            if try digest(tmp) == localHash { continue }
                        }
                    } else if !a.sameStore(b),
                              let srcDate = itemDate(item, place: a),
                              let dstDate = itemDate(matches[0], place: b) {
                        let tol = max(srcDate.tolerance, dstDate.tolerance)
                        if dstDate.date.timeIntervalSince(srcDate.date) >= -tol { continue }
                    } else if !a.sameStore(b), fileSize <= chunk {
                        let localHash = a.local ? try digest(a.url) : b.local ? try digest(b.url) : nil
                        let remote = a.local ? b : a
                        if let localHash, !remote.local {
                            let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                            defer { try? fm.removeItem(at: tmp) }
                            try remote.read(to: tmp)
                            if try digest(tmp) == localHash { continue }
                        }
                    }
                }
                if moving && matches.isEmpty && a.sameStore(b) && !a.s3 {
                    changes.append(Change(
                        step: .move,
                        target: b,
                        source: a,
                        before: nil,
                        original: stamp,
                        size: fileSize
                    ))
                } else {
                    changes.append(Change(
                        step: matches.isEmpty ? .copy : .replace,
                        target: b,
                        source: a,
                        before: old,
                        original: stamp,
                        size: fileSize
                    ))
                    if moving { changes.append(Change(step: .delete, target: a, before: stamp, movedTo: b)) }
                }
            }
        }
        if sync {
            for item in existing where !seen.contains(item.name) {
                guard !item.link else { throw Problem("Destination contains a link. Sync stopped.") }
                try remove(dest.child(item.name), folder: item.folder, version: item.version, extra: true, cache: cache)
            }
        }
    }

    static func build(_ a: Place, _ b: Place, items: [Item], mode: String, name: String? = nil) throws -> Plan {
        var plan = Plan(title: mode, sync: mode == "Sync", moving: mode == "Move" || mode == "Rename")
        if [a, b]
            .contains(where: {
                $0.local && $0.url.resolvingSymlinksInPath().path != $0.url.standardizedFileURL.path
            })
        {
            throw Problem("Choose the actual directory instead of a symlink.")
        }
        if mode == "Delete" {
            let folderRoots = try items.filter { $0.folder && !$0.link }.map { try a.child($0.name) }
            let cache = try prefetchSubtrees(parent: a, roots: folderRoots, failOnLink: true)
            for item in items {
                try plan.remove(a.child(item.name), folder: item.folder, version: item.version, cache: cache)
            }
        } else if plan.sync {
            if a.includes(b) || b.includes(a) { throw Problem("Sync needs two independent folders.") }
            var cache = [Place: [Item]]()
            if !a.supportsDeepList && !b.supportsDeepList && a.sameStore(b) {
                cache = try TreePrefetcher(maxWorkers: 8, failOnLink: false).run(roots: [a, b])
            } else {
                let lock = NSLock()
                var srcResult: Result<[Place: [Item]], Error>?
                var dstResult: Result<[Place: [Item]], Error>?
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    let r = Result { try prefetchSubtrees(parent: a, roots: [a], failOnLink: false) }
                    lock.withLock { srcResult = r }
                    group.leave()
                }
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    let r = Result { try prefetchSubtrees(parent: b, roots: [b], failOnLink: false) }
                    lock.withLock { dstResult = r }
                    group.leave()
                }
                group.wait()
                let srcCache = try srcResult!.get()
                let dstCache = try dstResult!.get()
                cache = srcCache
                for (k, v) in dstCache { cache[k] = v }
            }
            let srcItems = try cachedList(a, cache: cache)
            let dstItems = try cachedList(b, cache: cache)
            try plan.compare(a, b, items: srcItems, existing: dstItems, rename: name, cache: cache)
        } else {
            for item in items {
                let targetName = name ?? item.name
                let srcChild = try a.child(item.name), dstChild = try b.child(targetName)
                guard !srcChild.includes(dstChild), !dstChild.includes(srcChild)
                else { throw Problem("Choose separate source and destination folders.") }
            }
            let folderRoots = try items.filter { $0.folder && !$0.link }.map { try a.child($0.name) }
            var cache = [Place: [Item]]()
            let existing: [Item]
            if folderRoots.isEmpty {
                existing = try b.list(sorted: false)
            } else {
                let lock = NSLock()
                var srcResult: Result<[Place: [Item]], Error>?
                var dstResult: Result<[Item], Error>?
                let srcWorkers: Int? = (a.sameStore(b) && a.sftp) ? 7 : nil
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    let r = Result {
                        try prefetchSubtrees(parent: a, roots: folderRoots, failOnLink: false, maxWorkers: srcWorkers)
                    }
                    lock.withLock { srcResult = r }
                    group.leave()
                }
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    let r = Result { try b.list(sorted: false) }
                    lock.withLock { dstResult = r }
                    group.leave()
                }
                group.wait()
                cache = try srcResult!.get()
                existing = try dstResult!.get()

                if !plan.moving && name == nil {
                    let byName = Dictionary(grouping: existing, by: \.name)
                    var matchingDestRoots = [Place]()
                    for item in items where item.folder && !item.link {
                        let matches = byName[item.name] ?? []
                        if matches.count == 1 && matches[0].folder && !matches[0].link {
                            matchingDestRoots.append(try b.child(item.name))
                        }
                    }
                    if !matchingDestRoots.isEmpty {
                        var sourceRelDirs = Set<String>()
                        sourceRelDirs.reserveCapacity(cache.count)
                        for srcPlace in cache.keys {
                            if let rel = relativePath(of: srcPlace, under: a) {
                                sourceRelDirs.insert(rel)
                            }
                        }
                        let dstCache = try prefetchSubtrees(
                            parent: b,
                            roots: matchingDestRoots,
                            failOnLink: false,
                            shouldDescend: { dstPlace in
                                guard let rel = relativePath(of: dstPlace, under: b) else { return false }
                                return sourceRelDirs.contains(rel)
                            }
                        )
                        for (k, v) in dstCache { cache[k] = v }
                    }
                }
            }
            try plan.compare(a, b, items: items, existing: existing, rename: name, cache: cache)
        }
        return plan
    }
}
