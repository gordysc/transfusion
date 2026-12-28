import Foundation
import CryptoKit

let fm = FileManager.default
let binary = Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("transfusion")
let support = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Transfusion")
let chunk = 8 * 1024 * 1024
let resumeChunk = 64 * 1024 * 1024
/// Serialize password prompts and initial ControlMaster setup without blocking active transfers.
private let loginLock = NSLock()
// Access only under loginLock. Only cache classic credentials for the current session.
private var passwords = [UUID: Data]()

private func prompt(_ server: String, account: String?) throws -> Data {
    let task = Process(), pipe = Pipe()
    let dir = binary.deletingLastPathComponent()
    task.executableURL = dir.appendingPathComponent(dir.lastPathComponent == "MacOS" ? "../Resources/askpass" : "macos/askpass")
    let warning = server.hasPrefix("ftp:") || server.hasPrefix("http:") ? "Unencrypted connection. " : ""
    task.arguments = [warning + "Password for " + server]
    var env = ProcessInfo.processInfo.environment
    env["TF_SAVED_SERVER"] = account
    task.environment = env
    task.standardOutput = pipe
    try task.run()
    var answer = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    guard task.terminationStatus == 0 else { throw Problem("Sign-in cancelled.") }
    if answer.last == 10 { answer.removeLast() }
    return answer
}

struct Problem: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

func privateFolder(_ url: URL) throws {
    try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
}

func hasher(_ url: URL) throws -> SHA256 {
    let f = try FileHandle(forReadingFrom: url)
    defer { try? f.close() }
    var hash = SHA256()
    while let data = try f.read(upToCount: chunk), !data.isEmpty { hash.update(data: data) }
    return hash
}

func digest(_ url: URL) throws -> String {
    try Data(hasher(url).finalize()).base64EncodedString()
}

func localVersion(_ path: String) throws -> Version {
    var st = stat()
    guard Darwin.lstat(path, &st) == 0 else { throw Problem("Cannot read " + path) }
    guard (st.st_mode & S_IFMT) == S_IFREG else { throw Problem("Expected a regular file: " + path) }
    let tag = "local:\(st.st_size):\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec):\(st.st_ino)"
    return Version(etag: tag, size: Int(st.st_size))
}

func filesEqual(_ a: URL, _ b: URL) throws -> Bool {
    let fa = try FileHandle(forReadingFrom: a), fb = try FileHandle(forReadingFrom: b)
    defer { try? fa.close(); try? fb.close() }
    let block = 1024 * 1024
    while true {
        let da = try fa.read(upToCount: block) ?? Data()
        let db = try fb.read(upToCount: block) ?? Data()
        if da != db { return false }
        if da.isEmpty { return true }
    }
}

func sameVolume(_ a: URL, _ b: URL) -> Bool {
    guard let va = (try? a.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject,
          let vb = (try? b.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
    else { return true }
    return va.isEqual(vb)
}

func cloneLocal(_ source: URL, to dest: URL) -> Bool {
    let parent = dest.deletingLastPathComponent()
    let tmp = parent.appendingPathComponent(".transfusion-clone-" + UUID().uuidString)
    guard Darwin.clonefile(source.path, tmp.path, 0) == 0 else { return false }
    do {
        if fm.fileExists(atPath: dest.path) { _ = try fm.replaceItemAt(dest, withItemAt: tmp) }
        else { try fm.moveItem(at: tmp, to: dest) }
        return true
    } catch {
        try? fm.removeItem(at: tmp)
        return false
    }
}

struct Item: Codable, Hashable, Identifiable {
    let name: String
    let folder: Bool
    let size: String
    var mode: String?
    var link = false
    var version: String?
    var id: String { (folder ? "D" : "F") + name }
}

struct Version: Codable, Equatable { let etag: String; let size: Int }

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
    var address: String { root + path }
    var url: URL { URL(fileURLWithPath: path) }
    var leaf: String { (path as NSString).lastPathComponent }
    var title: String {
        local ? "This Mac" : flags.contains("--rustfs") ? "RustFS" : String(root.components(separatedBy: "://").last ?? root)
    }

    var socket: String { "/tmp/tf-" + session.uuidString + "/ssh" }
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

    @discardableResult func run(_ args: [String], register: ((Process) -> Void)? = nil) throws -> Data {
        let password = flags.contains("--password")
        let sftp = root.hasPrefix("sftp://")
        let bulk = args.first == "put" || args.first == "get"
        var sftpLocked = false
        var secret: Data?
        if password && !sftp {
            secret = try loginLock.withLock {
                try passwords[session] ?? prompt(root, account: passwordAccount)
            }
        } else if sftp && (password || !bulk) {
            // Only serialize while the master socket does not exist yet so active transfers never block browsing.
            if !fm.fileExists(atPath: socket) {
                loginLock.lock()
                sftpLocked = true
            }
        }
        defer { if sftpLocked { loginLock.unlock() } }
        let process = Process(), pipe = Pipe()
        process.executableURL = binary
        process.arguments = flags + args
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        var input: Pipe?
        if secret != nil {
            input = Pipe()
            process.standardInput = input
            var env = ProcessInfo.processInfo.environment
            env["TF_CLASSIC_STDIN"] = "1"
            process.environment = env
        } else if sftp && (password || !bulk) {
            let dir = URL(fileURLWithPath: socket).deletingLastPathComponent()
            try privateFolder(dir)
            var env = ProcessInfo.processInfo.environment
            if password { env["TF_SAVED_SERVER"] = passwordAccount }
            env["TF_WORKSPACE_SOCKET"] = socket
            process.environment = env
        }
        try process.run()
        register?(process)
        if let input, let secret {
            try input.fileHandleForWriting.write(contentsOf: secret)
            try input.fileHandleForWriting.close()
        }
        let result = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if secret != nil {
            loginLock.withLock { passwords[session] = process.terminationStatus == 0 ? secret : nil }
        }
        guard process.terminationStatus == 0
        else {
            throw Problem(String(decoding: result, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return result
    }

    func list() throws -> [Item] {
        if !local { return try JSONDecoder().decode([Item].self, from: run(["entries", address])) }
        return try fm.contentsOfDirectory(atPath: path).map { name in
            let itemPath = try child(name).path
            var st = stat()
            guard Darwin.lstat(itemPath, &st) == 0 else { throw Problem("Cannot read " + itemPath) }
            let kind = st.st_mode & S_IFMT
            let folder = kind == S_IFDIR
            let regular = kind == S_IFREG
            let ver = regular ? "local:\(st.st_size):\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec):\(st.st_ino)" : nil
            return Item(
                name: name,
                folder: folder,
                size: regular ? String(st.st_size) : "0",
                link: !folder && !regular,
                version: ver
            )
        }
        .sorted {
            $0.folder == $1.folder ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : $0.folder
        }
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
            guard try fm.attributesOfItem(atPath: path)[.type] as? FileAttributeType == .typeRegular
            else { return false }
            return try digest(url) == expected
        }
        let current = try version()
        if let size, size > 0, current.size != size { return false }
        return current.etag == expected
    }

    func check(_ expected: String?) throws {
        if local && parent.url.resolvingSymlinksInPath().path != parent.url.standardizedFileURL.path {
            throw Problem("Destination contains a symbolic link. Open the real folder instead.")
        }
        if let expected {
            let ok = (try? matches(expected)) ?? false
            guard ok else { throw Problem("Destination changed. Preview again: " + address) }
            return
        }
        if local {
            var st = stat()
            if Darwin.lstat(path, &st) == 0 {
                throw Problem("Destination changed. Preview again: " + address)
            }
            if fm.fileExists(atPath: path) {
                throw Problem("A case-insensitive name collision prevents this copy.")
            }
            return
        }
        let entries = try parent.list().filter { $0.name == leaf }
        guard entries.isEmpty else { throw Problem("Destination changed. Preview again: " + address) }
    }
}
