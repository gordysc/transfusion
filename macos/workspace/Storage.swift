import Foundation
import CryptoKit

let fm = FileManager.default
let binary = Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("transfusion")
let support = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Transfusion")
let chunk = 8 * 1024 * 1024
/// Serialize password prompts so two workers cannot establish the same master.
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

struct Item: Codable, Hashable, Identifiable {
    let name: String
    let folder: Bool
    let size: String
    var mode: String?
    var link = false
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

    @discardableResult func run(_ args: [String]) throws -> Data {
        let password = flags.contains("--password")
        if password { loginLock.lock() }
        defer { if password { loginLock.unlock() } }
        let process = Process(), pipe = Pipe()
        process.executableURL = binary
        process.arguments = flags + args
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        var input: Pipe?
        var secret: Data?
        if password && !root.hasPrefix("sftp://") {
            secret = try passwords[session] ?? prompt(root, account: passwordAccount)
            input = Pipe()
            process.standardInput = input
            var env = ProcessInfo.processInfo.environment
            env["TF_CLASSIC_STDIN"] = "1"
            process.environment = env
        } else if password {
            let dir = URL(fileURLWithPath: socket).deletingLastPathComponent()
            try privateFolder(dir)
            var env = ProcessInfo.processInfo.environment
            env["TF_SAVED_SERVER"] = passwordAccount
            env["TF_WORKSPACE_SOCKET"] = socket
            process.environment = env
        }
        try process.run()
        if let input, let secret {
            try input.fileHandleForWriting.write(contentsOf: secret)
            try input.fileHandleForWriting.close()
        }
        let result = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if let secret { passwords[session] = process.terminationStatus == 0 ? secret : nil }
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
            let attr = try fm.attributesOfItem(atPath: child(name).path)
            let type = attr[.type] as? FileAttributeType
            return Item(
                name: name,
                folder: type == .typeDirectory,
                size: String((attr[.size] as? NSNumber)?.intValue ?? 0),
                link: type != .typeDirectory && type != .typeRegular
            )
        }
        .sorted {
            $0.folder == $1.folder ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : $0.folder
        }
    }

    func version() throws -> Version { try JSONDecoder()
        .decode(Version.self, from: run(["version-of", address]))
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

    func read(to file: URL) throws {
        if local { try fm.copyItem(at: url, to: file) }
        else { try run(["get", address, file.path]) }
    }

    func write(from file: URL) throws {
        if local {
            if fm.fileExists(atPath: path) { _ = try fm.replaceItemAt(url, withItemAt: file) }
            else { try fm.moveItem(at: file, to: url) }
        } else { try run(["put", file.path, address]) }
    }

    func fingerprint() throws -> String {
        if local {
            guard try fm.attributesOfItem(atPath: path)[.type] as? FileAttributeType == .typeRegular
            else { throw Problem("Expected a regular file: " + path) }
            return try digest(url)
        }
        if s3 { return try version().etag }
        let tmp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: tmp) }
        try read(to: tmp)
        return try digest(tmp)
    }

    func check(_ expected: String?) throws {
        if local && parent.url.resolvingSymlinksInPath().path != parent.url.standardizedFileURL.path {
            throw Problem("Destination contains a symbolic link. Open the real folder instead.")
        }
        let entries = try parent.list().filter { $0.name == leaf }
        if entries.isEmpty, expected == nil {
            if local,
               fm
                   .fileExists(atPath: path)
            {
                throw Problem("A case-insensitive name collision prevents this copy.")
            }
            return
        }
        guard let expected, entries.count == 1, !entries[0].link, !entries[0].folder,
              try fingerprint() == expected
        else { throw Problem("Destination changed. Preview again: " + address) }
    }
}
