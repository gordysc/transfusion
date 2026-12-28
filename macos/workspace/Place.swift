import CryptoKit
import Foundation

private let deepListSchemes: Set<String> = [
    "sftp", "s3", "azure", "swift", "rackspace", "dropbox", "gdrive", "onedrive", "business", "box",
]

struct Place: Codable, Hashable {
    var root = ""
    var path = "/"
    var flags: [String] = []
    var session = UUID()
    var savedFolder: String?
    var savedName: String?
    // Bind the credential to the actual authority and SSH trust settings.
    var passwordAccount: String? {
        guard let savedFolder, flags.contains("--password") else { return nil }
        guard let scope = try? JSONEncoder().encode([savedName ?? ""] + flags) else { return nil }
        return root + savedFolder + "\n" + String(decoding: scope, as: UTF8.self)
    }
    var local: Bool { root.isEmpty }
    var virtualFolders: Bool { root.hasPrefix("swift://") || root.hasPrefix("rackspace://") }
    var s3: Bool { root.hasPrefix("s3://") }
    var sftp: Bool { root.hasPrefix("sftp://") }
    var classic: Bool { classicSchemes.contains(where: { root.hasPrefix($0 + "://") }) }
    var supportsDeepList: Bool {
        guard !local, let sep = root.range(of: "://") else { return false }
        return deepListSchemes.contains(String(root[..<sep.lowerBound]))
    }
    var hasSftpGlob: Bool {
        path == "/" || path == "/~" || path.contains("*") || path.contains("?") || path.contains("[") || path.contains("\\")
    }
    var supportsO1VersionCheck: Bool { !local && (!sftp || !hasSftpGlob) }
    var address: String { root + path }
    var url: URL { URL(fileURLWithPath: path) }
    var leaf: String { (path as NSString).lastPathComponent }
    var title: String {
        local ? "This Mac" : flags.contains("--rustfs") ? "RustFS" : String(root.components(separatedBy: "://").last ?? root)
    }

    var socket: String {
        let key = root + "\n" + flags.joined(separator: "\n")
        let tag = SHA256.hash(data: Data(key.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "/tmp/tf-" + session.uuidString.prefix(12) + "/" + tag
    }
    var parent: Place {
        var p = self
        p.path = (path as NSString).deletingLastPathComponent
        if p.path.isEmpty { p.path = "/" }
        return p
    }

    func child(_ name: String) throws -> Place {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw Problem("Unsafe filename") }
        var p = self
        p.path += (path.hasSuffix("/") ? "" : "/") + name
        return p
    }

    func sameStore(_ p: Place) -> Bool { root == p.root && flags == p.flags }
    func includes(_ p: Place) -> Bool {
        sameStore(p) && (path == p.path || p.path.hasPrefix(path == "/" ? "/" : path + "/"))
    }

    static func parse(_ raw: String, flags: [String] = []) throws -> Place {
        if raw.hasPrefix("/") { return Place(path: (raw as NSString).standardizingPath) }
        guard let sep = raw.range(of: "://"), ["sftp", "ftp", "ftps", "ftpsi", "http", "https", "s3", "swift", "rackspace", "dropbox", "gdrive", "onedrive", "business", "box", "azure"].contains(String(raw[..<sep.lowerBound])) else {
            throw Problem("Enter an absolute path, sftp://user@host/~/ or s3://bucket/")
        }
        let tail = raw[sep.upperBound...]
        let end = tail.firstIndex(of: "/") ?? raw.endIndex
        let host = tail[..<end]
        guard !host.isEmpty, !host.contains("?"), !host.contains("#"),
              !host.split(separator: "@").dropLast().contains(where: { $0.contains(":") })
        else { throw Problem("Remove credentials from the address.") }
        var path = String(raw[end...])
        if path.isEmpty { path = raw.hasPrefix("sftp:") ? "/~" : "/" }
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        guard !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
        else { throw Problem("Use an absolute folder path.") }
        var options = flags
        if classicSchemes.contains(String(raw[..<sep.lowerBound])), host.contains("@"), !options.contains("--password") {
            options.append("--password")
        }
        return Place(root: String(raw[..<end]), path: path, flags: options)
    }

    private static func isMetadataTag(_ value: String) -> Bool {
        value.hasPrefix("local:") || value.hasPrefix("sftp:") || value.hasPrefix("ftp:") ||
            value.hasPrefix("dav:") || value.hasPrefix("cloud:") || value.hasPrefix("drive:")
    }

    static func isRemoteConflictError(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("not a regular file")
            || lower.contains("expected a regular remote")
            || lower.contains("ambiguous or stale google drive name")
    }

    static func isRemoteNotFoundError(_ message: String) -> Bool {
        let lower = message.lowercased()
        if lower.contains("remote file not found") || lower.contains("no such file") { return true }
        if lower.contains("can't ls:") && lower.contains("not found") { return true }
        if lower.contains("404") && lower.contains("not found") { return true }
        if lower.contains("550") && (lower.contains("not found") || lower.contains("no such file")
            || lower.contains("does not exist") || lower.contains("doesn't exist"))
        {
            return true
        }
        return false
    }

    func localItem(named name: String) throws -> Item? {
        let itemPath = try child(name).path
        var st = stat()
        guard Darwin.lstat(itemPath, &st) == 0 else { return nil }
        if let diskName = exactOnDiskLeaf(itemPath), diskName != name { return nil }
        let kind = st.st_mode & S_IFMT
        let folder = kind == S_IFDIR
        let regular = kind == S_IFREG
        let ver = regular ? "local:\(st.st_size):\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec):\(st.st_ino)" : nil
        let mod: Date? = regular ? Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9) : nil
        return Item(
            name: name,
            folder: folder,
            size: regular ? String(st.st_size) : "0",
            link: !folder && !regular,
            version: ver,
            modified: mod
        )
    }

    static func buildTree(from entries: [Item]) -> [String: [Item]]? {
        var byDir = [String: [Item]]()
        byDir[""] = []
        var folderIndices = [String: [String: Int]]()

        func ensureFolderChain(_ components: ArraySlice<String>) -> Bool {
            var parentRel = ""
            for comp in components {
                guard !comp.isEmpty, comp != ".", comp != "..",
                      !comp.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
                else { return false }
                let childRel = parentRel.isEmpty ? comp : parentRel + "/" + comp
                if folderIndices[parentRel]?[comp] == nil {
                    let idx = byDir[parentRel, default: []].count
                    byDir[parentRel, default: []].append(Item(name: comp, folder: true, size: ""))
                    folderIndices[parentRel, default: [:]][comp] = idx
                }
                if byDir[childRel] == nil {
                    byDir[childRel] = []
                }
                parentRel = childRel
            }
            return true
        }

        for entry in entries {
            let rawPath = entry.name
            guard !rawPath.isEmpty, !rawPath.hasPrefix("/"), !rawPath.hasSuffix("/") else { return nil }
            let parts = rawPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard !parts.isEmpty else { return nil }
            let leaf = parts[parts.count - 1]
            guard !leaf.isEmpty, leaf != ".", leaf != "..",
                  !leaf.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            else { return nil }
            if parts.count > 1 {
                guard ensureFolderChain(parts[0 ..< parts.count - 1]) else { return nil }
            }
            let parentRel = parts.count > 1 ? parts[0 ..< parts.count - 1].joined(separator: "/") : ""
            if entry.folder {
                if let existingIdx = folderIndices[parentRel]?[leaf] {
                    if entry.link { byDir[parentRel]?[existingIdx].link = true }
                    if let m = entry.mode, byDir[parentRel]?[existingIdx].mode == nil {
                        byDir[parentRel]?[existingIdx].mode = m
                    }
                } else {
                    let idx = byDir[parentRel, default: []].count
                    byDir[parentRel, default: []].append(Item(
                        name: leaf,
                        folder: true,
                        size: entry.size,
                        mode: entry.mode,
                        link: entry.link,
                        version: entry.version
                    ))
                    folderIndices[parentRel, default: [:]][leaf] = idx
                }
                if byDir[rawPath] == nil {
                    byDir[rawPath] = []
                }
            } else {
                byDir[parentRel, default: []].append(Item(
                    name: leaf,
                    folder: false,
                    size: entry.size,
                    mode: entry.mode,
                    link: entry.link,
                    version: entry.version,
                    modified: entry.modified
                ))
            }
        }

        for key in byDir.keys {
            byDir[key]?.sort { a, b in
                if a.folder != b.folder { return a.folder }
                return a.name.utf8.lexicographicallyPrecedes(b.name.utf8)
            }
        }
        return byDir
    }

    func listTree(register: ((Process) -> Void)? = nil) -> [String: [Item]]? {
        guard supportsDeepList else { return nil }
        guard let data = try? run(["entries-tree", address], register: register),
              let entries = try? JSONDecoder().decode([Item].self, from: data)
        else { return nil }
        return Self.buildTree(from: entries)
    }

    func list(sorted: Bool = true, register: ((Process) -> Void)? = nil) throws -> [Item] {
        if !local { return try JSONDecoder().decode([Item].self, from: run(["entries", address], register: register)) }
        guard let dir = Darwin.opendir(path) else {
            let err = errno
            throw Problem("Cannot open folder \(path): \(String(cString: strerror(err)))")
        }
        defer { Darwin.closedir(dir) }
        let fd = Darwin.dirfd(dir)
        var items = [Item]()
        while let entry = Darwin.readdir(dir) {
            let nameLen = Int(entry.pointee.d_namlen)
            let isDot: Bool = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: UInt8.self, capacity: nameLen) { b in
                    (nameLen == 1 && b[0] == 0x2E) || (nameLen == 2 && b[0] == 0x2E && b[1] == 0x2E)
                }
            }
            if isDot { continue }
            var st = stat()
            let rc: Int32 = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: nameLen + 1) { cstr in
                    Darwin.fstatat(fd, cstr, &st, AT_SYMLINK_NOFOLLOW)
                }
            }
            guard rc == 0 else {
                let err = errno
                throw Problem("Cannot read item in \(path): \(String(cString: strerror(err)))")
            }
            let name: String = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: UInt8.self, capacity: nameLen) { bytes in
                    String(decoding: UnsafeBufferPointer(start: bytes, count: nameLen), as: UTF8.self)
                }
            }
            guard !name.isEmpty,
                  !name.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F }),
                  !name.unicodeScalars.contains(where: { $0.value >= 0x80 && CharacterSet.controlCharacters.contains($0) })
            else { throw Problem("Unsafe filename") }
            let kind = st.st_mode & S_IFMT
            let folder = kind == S_IFDIR
            let regular = kind == S_IFREG
            let ver = regular ? "local:\(st.st_size):\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec):\(st.st_ino)" : nil
            let mod: Date? = regular ? Date(timeIntervalSince1970: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9) : nil
            items.append(Item(
                name: name,
                folder: folder,
                size: regular ? String(st.st_size) : "0",
                link: !folder && !regular,
                version: ver,
                modified: mod
            ))
        }
        if sorted {
            return Item.prepare(items, alreadySorted: false, formatSizes: false)
        }
        return items
    }

    func version() throws -> Version {
        if local { return try localVersion(path) }
        return try JSONDecoder().decode(Version.self, from: run(["version-of", address]))
    }

    func makeFolder() throws {
        if local { try fm.createDirectory(at: url, withIntermediateDirectories: false) }
        else { try run(["mkdir", address]) }
    }

    func remove(folder: Bool) throws {
        guard path != "/", path != "/~" else { throw Problem("Cannot delete a root") }
        if local {
            let rc = folder ? Darwin.rmdir(path) : Darwin.unlink(path)
            if rc != 0 { throw Problem("Cannot remove " + path) }
        } else { try run([folder ? "remove-empty" : "remove-file", address]) }
    }

    func read(to file: URL, register: ((Process) -> Void)? = nil) throws {
        if local { try fm.copyItem(at: url, to: file) }
        else { try run(["get", address, file.path], register: register) }
    }

    func write(from file: URL, register: ((Process) -> Void)? = nil) throws {
        if local {
            if fm.fileExists(atPath: path) { _ = try fm.replaceItemAt(url, withItemAt: file) }
            else { try fm.moveItem(at: file, to: url) }
        } else { try run(["put", file.path, address], register: register) }
    }

    func fingerprint() throws -> String {
        try version().etag
    }

    func matches(_ expected: String, size: Int? = nil) throws -> Bool {
        if local && !Self.isMetadataTag(expected) {
            var st = stat()
            guard Darwin.lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG
            else { return false }
            return try digest(url) == expected
        }
        let current = try version()
        if let size, size > 0, current.size != size { return false }
        return current.etag == expected
    }

    func check(_ expected: String?) throws {
        if local {
            if parent.url.resolvingSymlinksInPath().path != parent.url.standardizedFileURL.path {
                throw Problem("Destination contains a symbolic link. Open the real folder instead.")
            }
            var pst = stat()
            guard Darwin.lstat(parent.path, &pst) == 0, (pst.st_mode & S_IFMT) == S_IFDIR
            else { throw Problem("Destination folder is missing: " + parent.address) }
            var st = stat()
            if Darwin.lstat(path, &st) != 0 {
                if errno == ENOENT, expected == nil { return }
                throw Problem("Destination changed. Preview again: " + address)
            }
            if let diskName = exactOnDiskLeaf(path) {
                if diskName != leaf {
                    if expected == nil {
                        throw Problem("A case-insensitive name collision prevents this copy.")
                    }
                    throw Problem("Destination changed. Preview again: " + address)
                }
                guard let expected, (st.st_mode & S_IFMT) == S_IFREG, (try? matches(expected)) == true
                else { throw Problem("Destination changed. Preview again: " + address) }
                return
            }
            // Fallback for non-APFS/virtual filesystems where getattrlist(ATTR_CMN_NAME) is unsupported.
        }
        if let expected {
            let ok = (try? matches(expected)) ?? false
            guard ok else { throw Problem("Destination changed. Preview again: " + address) }
            return
        }
        if supportsO1VersionCheck {
            do {
                _ = try version()
                throw Problem("Destination changed. Preview again: " + address)
            } catch let problem as Problem {
                let msg = problem.localizedDescription
                if Self.isRemoteConflictError(msg) {
                    throw Problem("Destination changed. Preview again: " + address)
                }
                if Self.isRemoteNotFoundError(msg) { return }
                throw problem
            }
        }
        let entries = try parent.list(sorted: false).filter { $0.name == leaf }
        if entries.isEmpty {
            if local, fm.fileExists(atPath: path) {
                throw Problem("A case-insensitive name collision prevents this copy.")
            }
            return
        }
        throw Problem("Destination changed. Preview again: " + address)
    }
}
