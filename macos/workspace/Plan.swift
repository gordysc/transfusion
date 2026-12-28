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

    mutating func remove(_ p: Place, folder: Bool, version: String? = nil, extra: Bool = false) throws {
        if folder {
            for entry in try p.list(sorted: false) {
                guard !entry.link else { throw Problem("Cannot recursively remove a folder containing links.") }
                try remove(p.child(entry.name), folder: entry.folder, version: entry.version, extra: extra)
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
        existingByName: [String: [Item]]? = nil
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
                let children = try a.list(sorted: false)
                if b.virtualFolders && children.isEmpty {
                    throw Problem("Swift cannot represent empty folders. Choose files or a populated folder.")
                }
                if matches.isEmpty && !b.virtualFolders { changes.append(Change(step: .mkdir, target: b)) }
                try compare(a, b, items: children, existing: matches.isEmpty ? [] : b.list(sorted: false))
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
                try remove(dest.child(item.name), folder: item.folder, version: item.version, extra: true)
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
            for item in items { try plan.remove(a.child(item.name), folder: item.folder, version: item.version) }
        } else {
            if plan.sync,
               a.includes(b) || b.includes(a) { throw Problem("Sync needs two independent folders.") }
            try plan.compare(a, b, items: plan.sync ? a.list(sorted: false) : items, existing: b.list(sorted: false), rename: name)
        }
        return plan
    }
}
