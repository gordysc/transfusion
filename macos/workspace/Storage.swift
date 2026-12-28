import Foundation
import CryptoKit

let fm = FileManager.default
let binary = Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("transfusion")
let support = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Transfusion")
let chunk = 8 * 1024 * 1024
let resumeChunk = 64 * 1024 * 1024
private let deepListSchemes: Set<String> = [
    "sftp", "s3", "azure", "swift", "rackspace", "dropbox", "gdrive", "onedrive", "business", "box",
]
/// Serialize password prompts and initial ControlMaster setup without blocking active transfers.
private let loginLock = NSLock()
// Access only under loginLock. Only cache classic credentials for the current session.
private var passwords = [UUID: Data]()
private var classicSessionDirs = Set<URL>()
private var s3SessionDirs = Set<URL>()

private func sendUnixShutdown(_ socketPath: String, payload: String) {
    var addr = sockaddr_un()
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
    let bytes = Array(socketPath.utf8)
    guard bytes.count < maxLen else { return }
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return }
    defer { Darwin.close(fd) }
    var noSigPipe: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    var tv = timeval(tv_sec: 1, tv_usec: 0)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        for (i, b) in bytes.enumerated() { raw[i] = b }
        raw[bytes.count] = 0
    }
    let connected = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected == 0 else { return }
    let body = Array(payload.utf8)
    var n = UInt32(body.count).bigEndian
    var frame = withUnsafeBytes(of: &n) { Array($0) }
    frame.append(contentsOf: body)
    _ = frame.withUnsafeBytes { raw in Darwin.send(fd, raw.baseAddress!, raw.count, 0) }
    var reply = [UInt8](repeating: 0, count: 64)
    _ = Darwin.recv(fd, &reply, reply.count, 0)
}

private func sendClassicShutdown(_ socketPath: String) {
    sendUnixShutdown(socketPath, payload: "{\"op\":\"shutdown\"}")
}

private func sendS3Shutdown(_ socketPath: String) {
    sendUnixShutdown(socketPath, payload: "{\"kind\":\"shutdown\"}")
}

func closeClassicSessionDir(_ dir: URL) {
    if let names = try? fm.contentsOfDirectory(atPath: dir.path) {
        for name in names where name.hasPrefix("c-") {
            let path = dir.appendingPathComponent(name).path
            if name.hasSuffix(".sock") {
                sendClassicShutdown(path)
                Darwin.unlink(path)
            } else if name.hasSuffix(".sock.lock") {
                Darwin.unlink(path)
            }
        }
    }
    _ = Darwin.rmdir(dir.path)
}

func closeS3SessionDir(_ dir: URL) {
    if let names = try? fm.contentsOfDirectory(atPath: dir.path) {
        for name in names where name.hasPrefix("s3-") {
            let path = dir.appendingPathComponent(name).path
            if name.hasSuffix(".sock") {
                sendS3Shutdown(path)
                Darwin.unlink(path)
            } else if name.hasSuffix(".sock.lock") {
                Darwin.unlink(path)
            }
        }
    }
    _ = Darwin.rmdir(dir.path)
}

func closeAllClassicSessions() {
    let dirs = loginLock.withLock { () -> [URL] in
        passwords.removeAll()
        let all = Array(classicSessionDirs)
        classicSessionDirs.removeAll()
        return all
    }
    for dir in dirs { closeClassicSessionDir(dir) }
}

func closeAllS3Sessions() {
    let dirs = loginLock.withLock { () -> [URL] in
        let all = Array(s3SessionDirs)
        s3SessionDirs.removeAll()
        return all
    }
    for dir in dirs { closeS3SessionDir(dir) }
}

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
    while true {
        let done = try autoreleasepool { () -> Bool in
            guard let data = try f.read(upToCount: chunk), !data.isEmpty else { return true }
            hash.update(data: data)
            return false
        }
        if done { break }
    }
    return hash
}

func exactOnDiskLeaf(_ path: String) -> String? {
    var list = attrlist()
    list.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
    list.commonattr = attrgroup_t(ATTR_CMN_NAME)
    var buf = [UInt8](repeating: 0, count: 4096)
    let rc = buf.withUnsafeMutableBytes { raw in
        getattrlist(path, &list, raw.baseAddress!, raw.count, UInt32(FSOPT_NOFOLLOW))
    }
    guard rc == 0 else { return nil }
    return buf.withUnsafeBytes { raw in
        let refOffset = 4
        let dataOffset = Int(raw.load(fromByteOffset: refOffset, as: Int32.self))
        let dataLen = Int(raw.load(fromByteOffset: refOffset + 4, as: UInt32.self))
        let start = refOffset + dataOffset
        guard start >= 0, dataLen > 0, start + dataLen <= raw.count else { return nil }
        let len = raw[start + dataLen - 1] == 0 ? dataLen - 1 : dataLen
        return String(decoding: raw[start ..< start + len], as: UTF8.self)
    }
}

func digest(_ url: URL) throws -> String {
    try Data(hasher(url).finalize()).base64EncodedString()
}

func md5ETag(_ url: URL) throws -> String {
    let f = try FileHandle(forReadingFrom: url)
    defer { try? f.close() }
    var hash = Insecure.MD5()
    while true {
        let done = try autoreleasepool { () -> Bool in
            guard let data = try f.read(upToCount: chunk), !data.isEmpty else { return true }
            hash.update(data: data)
            return false
        }
        if done { break }
    }
    let hex = hash.finalize().map { String(format: "%02x", $0) }.joined()
    return "\"\(hex)\""
}

func isSinglePartETag(_ etag: String) -> Bool {
    guard etag.count == 34, etag.first == "\"", etag.last == "\"" else { return false }
    return etag.dropFirst().dropLast().allSatisfy(\.isHexDigit)
}

func parseISO8601Date(_ raw: String) -> Date? {
    guard !raw.isEmpty else { return nil }
    let b = Array(raw.utf8)
    if b.count >= 20, b[4] == 0x2D, b[7] == 0x2D, (b[10] == 0x54 || b[10] == 0x74),
       b[13] == 0x3A, b[16] == 0x3A
    {
        func digits(_ start: Int, _ count: Int) -> Int? {
            var v = 0
            for i in start ..< (start + count) {
                let c = b[i]
                guard c >= 0x30 && c <= 0x39 else { return nil }
                v = v * 10 + Int(c - 0x30)
            }
            return v
        }
        if let year = digits(0, 4), let month = digits(5, 2), let day = digits(8, 2),
           let hour = digits(11, 2), let minute = digits(14, 2), let second = digits(17, 2),
           month >= 1, month <= 12, day >= 1, day <= 31,
           hour <= 23, minute <= 59, second <= 60
        {
            var idx = 19
            var frac = 0.0
            if idx < b.count && b[idx] == 0x2E {
                idx += 1
                var scale = 0.1
                let fracStart = idx
                while idx < b.count && b[idx] >= 0x30 && b[idx] <= 0x39 {
                    frac += Double(b[idx] - 0x30) * scale
                    scale *= 0.1
                    idx += 1
                }
                if idx == fracStart { return nil }
            }
            var tzOffset: Int? = nil
            if idx == b.count - 1 && (b[idx] == 0x5A || b[idx] == 0x7A) {
                tzOffset = 0
            } else if idx + 6 == b.count && (b[idx] == 0x2B || b[idx] == 0x2D) && b[idx + 3] == 0x3A,
                      let tzH = digits(idx + 1, 2), let tzM = digits(idx + 4, 2),
                      tzH <= 23, tzM <= 59
            {
                let sign = b[idx] == 0x2B ? 1 : -1
                tzOffset = sign * (tzH * 3600 + tzM * 60)
            } else if idx + 5 == b.count && (b[idx] == 0x2B || b[idx] == 0x2D),
                      let tzH = digits(idx + 1, 2), let tzM = digits(idx + 3, 2),
                      tzH <= 23, tzM <= 59
            {
                let sign = b[idx] == 0x2B ? 1 : -1
                tzOffset = sign * (tzH * 3600 + tzM * 60)
            }
            if let tz = tzOffset {
                let y = year - (month <= 2 ? 1 : 0)
                let era = (y >= 0 ? y : y - 399) / 400
                let yoe = y - era * 400
                let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
                let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
                let days = era * 146097 + doe - 719468
                let secs = Double(days * 86400 + hour * 3600 + minute * 60 + second - tz) + frac
                return Date(timeIntervalSince1970: secs)
            }
        }
    }
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = iso.date(from: raw) { return d }
    iso.formatOptions = [.withInternetDateTime]
    return iso.date(from: raw)
}

func formatISO8601Date(_ date: Date) -> String {
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return iso.string(from: date)
}

struct StampDate {
    let date: Date
    let tolerance: TimeInterval
}

func itemDate(_ item: Item, place: Place) -> StampDate? {
    if place.local {
        if let m = item.modified { return StampDate(date: m, tolerance: 1) }
        if let m = (try? fm.attributesOfItem(atPath: place.path)[.modificationDate]) as? Date {
            return StampDate(date: m, tolerance: 1)
        }
        return nil
    }
    if place.s3 {
        if let m = item.modified { return StampDate(date: m, tolerance: 2) }
        return nil
    }
    guard let token = item.versionToken else { return nil }
    if token.hasPrefix("sftp:") || token.hasPrefix("ftp:") {
        let raw: String
        if token.hasPrefix("sftp:") {
            let p4 = token.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
            if p4.count == 4, p4[2].isEmpty || (p4[2].count == 3 && p4[2].allSatisfy(\.isNumber)) {
                raw = String(p4[3])
            } else {
                let p3 = token.split(separator: ":", maxSplits: 2)
                guard p3.count == 3 else { return nil }
                raw = String(p3[2])
            }
        } else {
            let p3 = token.split(separator: ":", maxSplits: 2)
            guard p3.count == 3 else { return nil }
            raw = String(p3[2])
        }
        if raw.count >= 14, raw.prefix(14).allSatisfy(\.isNumber) {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone(secondsFromGMT: 0)
            f.dateFormat = "yyyyMMddHHmmss"
            if let d = f.date(from: String(raw.prefix(14))) { return StampDate(date: d, tolerance: 2) }
        }
        if token.hasPrefix("sftp:"), !raw.isEmpty, raw.count <= 13, raw.allSatisfy(\.isNumber),
           let epoch = TimeInterval(raw), epoch > 0 {
            return StampDate(date: Date(timeIntervalSince1970: epoch), tolerance: 2)
        }
        let tokens = raw.split(whereSeparator: { $0 == " " || $0 == "-" })
        if tokens.count == 3 {
            let joined = tokens.joined(separator: " ")
            let now = Date()
            let year = Calendar(identifier: .gregorian).component(.year, from: now)
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone.current
            if tokens[2].contains(":") {
                f.dateFormat = "yyyy MMM d HH:mm"
                if var d = f.date(from: "\(year) \(joined)") {
                    if d.timeIntervalSince(now) > 48 * 3600 {
                        d = f.date(from: "\(year - 1) \(joined)") ?? d
                    }
                    return StampDate(date: d, tolerance: 60)
                }
            } else {
                f.dateFormat = "MMM d yyyy"
                if let d = f.date(from: joined) { return StampDate(date: d, tolerance: 86400) }
            }
        }
        return nil
    }
    if token.hasPrefix("cloud:") || token.hasPrefix("drive:") {
        let parts = token.split(separator: ":", maxSplits: 2)
        guard parts.count == 3 else { return nil }
        let rest = String(parts[2])
        if let d = parseISO8601Date(rest) { return StampDate(date: d, tolerance: 2) }
        if let z = rest.firstIndex(of: "Z"), let d = parseISO8601Date(String(rest[...z])) {
            return StampDate(date: d, tolerance: 2)
        }
        return nil
    }
    if token.hasPrefix("dav:") {
        let parts = token.split(separator: ":", maxSplits: 2)
        guard parts.count == 3 else { return nil }
        let raw = String(parts[2].split(separator: "|", maxSplits: 1).first ?? parts[2])
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let d = f.date(from: raw) { return StampDate(date: d, tolerance: 2) }
    }
    return nil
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
        let state = try autoreleasepool { () -> Int in
            let da = try fa.read(upToCount: block) ?? Data()
            let db = try fb.read(upToCount: block) ?? Data()
            if da != db { return -1 }
            return da.isEmpty ? 1 : 0
        }
        if state != 0 { return state == 1 }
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
    var link: Bool
    var version: String?
    var modified: Date?
    let id: String
    let sizeInt: Int64
    var formattedSize: String
    var nameOrder: Int
    var versionToken: String? {
        guard let version, !version.isEmpty else { return nil }
        return version
    }

    enum CodingKeys: String, CodingKey {
        case name, folder, size, mode, link, version, modified
    }

    init(
        name: String,
        folder: Bool,
        size: String,
        mode: String? = nil,
        link: Bool = false,
        version: String? = nil,
        modified: Date? = nil,
        formattedSize: String = "",
        nameOrder: Int = -1
    ) {
        self.name = name
        self.folder = folder
        self.size = size
        self.mode = mode
        self.link = link
        self.version = version
        self.modified = modified
        self.id = (folder ? "D" : "F") + name
        self.sizeInt = Int64(size) ?? 0
        self.formattedSize = formattedSize
        self.nameOrder = nameOrder
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let name = try c.decode(String.self, forKey: .name)
        let folder = try c.decode(Bool.self, forKey: .folder)
        let size = try c.decode(String.self, forKey: .size)
        let mode = try c.decodeIfPresent(String.self, forKey: .mode)
        let link = try c.decodeIfPresent(Bool.self, forKey: .link) ?? false
        let version = try c.decodeIfPresent(String.self, forKey: .version)
        let modifiedRaw = try c.decodeIfPresent(String.self, forKey: .modified)
        let modified = modifiedRaw.flatMap(parseISO8601Date)
        self.init(name: name, folder: folder, size: size, mode: mode, link: link, version: version, modified: modified)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        try c.encode(folder, forKey: .folder)
        try c.encode(size, forKey: .size)
        try c.encodeIfPresent(mode, forKey: .mode)
        try c.encode(link, forKey: .link)
        try c.encodeIfPresent(version, forKey: .version)
        if let modified {
            try c.encode(formatISO8601Date(modified), forKey: .modified)
        }
    }

    static func == (lhs: Item, rhs: Item) -> Bool {
        lhs.id == rhs.id && lhs.size == rhs.size && lhs.mode == rhs.mode && lhs.link == rhs.link && lhs.version == rhs.version
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(size)
        hasher.combine(mode)
        hasher.combine(link)
        hasher.combine(version)
    }

    /// Sort once by (folder desc, localizedStandardCompare asc), assign `nameOrder`,
    /// and optionally precompute `formattedSize` off the main thread.
    static func prepare(_ items: [Item], alreadySorted: Bool = false, formatSizes: Bool = true) -> [Item] {
        var out = items
        if !alreadySorted {
            out.sort { a, b in
                if a.folder != b.folder { return a.folder }
                let ord = a.name.localizedStandardCompare(b.name)
                return ord == .orderedSame ? a.name < b.name : ord == .orderedAscending
            }
        }
        let formatter: ByteCountFormatter? = formatSizes ? {
            let f = ByteCountFormatter()
            f.countStyle = .file
            return f
        }() : nil
        for i in out.indices {
            out[i].nameOrder = i
            if let formatter, !out[i].folder, out[i].formattedSize.isEmpty {
                out[i].formattedSize = formatter.string(fromByteCount: out[i].sizeInt)
            }
        }
        return out
    }
}

struct Version: Codable, Equatable { let etag: String; let size: Int }

struct BatchStepError: Codable, Equatable {
    let index: Int
    let message: String
}

struct BatchReport: Codable, Equatable {
    let completed: Int
    let failures: [BatchStepError]
}

struct BatchVersion: Codable, Equatable {
    let ok: Bool
    let etag: String
    let size: Int
    let error: String
}

struct S3BatchItemResult: Codable, Equatable {
    let ok: Bool
    let etag: String
    let size: Int
    let error: String
}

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

    func closeSession() {
        let dir = URL(fileURLWithPath: socket).deletingLastPathComponent()
        let (shouldCloseClassic, shouldCloseS3) = loginLock.withLock { () -> (Bool, Bool) in
            passwords[session] = nil
            return (classicSessionDirs.remove(dir) != nil, s3SessionDirs.remove(dir) != nil)
        }
        if shouldCloseClassic || classic {
            closeClassicSessionDir(dir)
        }
        if shouldCloseS3 || s3 {
            closeS3SessionDir(dir)
        }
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

    private func runProcess(
        _ args: [String],
        separateStderr: Bool,
        register: ((Process) -> Void)?
    ) throws -> (Int32, Data, Data) {
        let password = flags.contains("--password")
        let sftp = root.hasPrefix("sftp://")
        let isClassic = classic
        var holdingLoginLock = false
        if sftp && !fm.fileExists(atPath: socket) {
            loginLock.lock()
            if fm.fileExists(atPath: socket) {
                loginLock.unlock()
            } else {
                holdingLoginLock = true
            }
        }
        defer { if holdingLoginLock { loginLock.unlock() } }
        var secret: Data?
        if password && !sftp {
            secret = try loginLock.withLock {
                if let cached = passwords[session] { return cached }
                let entered = try prompt(root, account: passwordAccount)
                passwords[session] = entered
                return entered
            }
        }
        let process = Process(), outPipe = Pipe()
        let errPipe = separateStderr ? Pipe() : outPipe
        process.executableURL = binary
        process.arguments = flags + args
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outPipe
        process.standardError = errPipe
        var input: Pipe?
        if secret != nil {
            input = Pipe()
            process.standardInput = input
            var env = ProcessInfo.processInfo.environment
            env["TF_CLASSIC_STDIN"] = "1"
            if isClassic {
                let dir = URL(fileURLWithPath: socket).deletingLastPathComponent()
                try loginLock.withLock {
                    try privateFolder(dir)
                    classicSessionDirs.insert(dir)
                }
                env["TF_WORKSPACE_SOCKET"] = socket
            }
            process.environment = env
        } else if sftp || isClassic || s3 {
            let dir = URL(fileURLWithPath: socket).deletingLastPathComponent()
            if holdingLoginLock { try privateFolder(dir) }
            else {
                try loginLock.withLock {
                    try privateFolder(dir)
                    if isClassic { classicSessionDirs.insert(dir) }
                    if s3 { s3SessionDirs.insert(dir) }
                }
            }
            var env = ProcessInfo.processInfo.environment
            if sftp && password { env["TF_SAVED_SERVER"] = passwordAccount }
            env["TF_WORKSPACE_SOCKET"] = socket
            process.environment = env
        }
        try process.run()
        register?(process)
        if let input, let secret {
            try input.fileHandleForWriting.write(contentsOf: secret)
            try input.fileHandleForWriting.close()
        }
        var errData = Data()
        let errGroup = DispatchGroup()
        if separateStderr {
            errGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                errGroup.leave()
            }
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        if separateStderr { errGroup.wait() }
        process.waitUntilExit()
        if let secret, process.terminationStatus != 0 {
            loginLock.withLock {
                if passwords[session] == secret { passwords[session] = nil }
            }
        }
        return (process.terminationStatus, outData, errData)
    }

    @discardableResult func run(_ args: [String], register: ((Process) -> Void)? = nil) throws -> Data {
        let (status, outData, errData) = try runProcess(args, separateStderr: true, register: register)
        guard status == 0 else {
            let errText = String(decoding: errData, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let outText = String(decoding: outData, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw Problem(errText.isEmpty ? outText : errText)
        }
        return outData
    }

    func runBatch(_ args: [String], register: ((Process) -> Void)? = nil) throws -> BatchReport {
        let (status, outData, errData) = try runProcess(args, separateStderr: true, register: register)
        if status == 0 {
            if !outData.isEmpty, let report = try? JSONDecoder().decode(BatchReport.self, from: outData) {
                return report
            }
            return BatchReport(completed: 0, failures: [])
        }
        if status == 1, !outData.isEmpty, let report = try? JSONDecoder().decode(BatchReport.self, from: outData) {
            return report
        }
        let errText = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let outText = String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        throw Problem(errText.isEmpty ? outText : errText)
    }

    func versionsBatch(_ places: [Place], register: ((Process) -> Void)? = nil) throws -> [BatchVersion] {
        guard !places.isEmpty else { return [] }
        let (status, outData, errData) = try runProcess(
            ["version-of"] + places.map(\.address),
            separateStderr: true,
            register: register
        )
        guard status == 0 else {
            let errText = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let outText = String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Problem(errText.isEmpty ? outText : errText)
        }
        let decoded = try JSONDecoder().decode([BatchVersion].self, from: outData)
        guard decoded.count == places.count else {
            throw Problem("Incomplete batch version response.")
        }
        return decoded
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

    func runSftpBatch(_ ops: [[String: Any]], register: ((Process) -> Void)? = nil) throws -> [String] {
        guard sftp, !ops.isEmpty else { return [] }
        let password = flags.contains("--password")
        var holdingLoginLock = false
        if !fm.fileExists(atPath: socket) {
            loginLock.lock()
            if fm.fileExists(atPath: socket) {
                loginLock.unlock()
            } else {
                holdingLoginLock = true
            }
        }
        defer { if holdingLoginLock { loginLock.unlock() } }
        let dir = URL(fileURLWithPath: socket).deletingLastPathComponent()
        if holdingLoginLock { try privateFolder(dir) }
        else { try loginLock.withLock { try privateFolder(dir) } }
        var payload = Data()
        for op in ops {
            payload.append(try JSONSerialization.data(withJSONObject: op))
            payload.append(0x0A)
        }
        let process = Process(), outPipe = Pipe(), errPipe = Pipe(), inPipe = Pipe()
        process.executableURL = binary
        process.arguments = flags + ["sftp-batch", root]
        var env = ProcessInfo.processInfo.environment
        if password { env["TF_SAVED_SERVER"] = passwordAccount }
        env["TF_WORKSPACE_SOCKET"] = socket
        process.environment = env
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()
        register?(process)
        try inPipe.fileHandleForWriting.write(contentsOf: payload)
        try inPipe.fileHandleForWriting.close()
        var errData = Data()
        let errGroup = DispatchGroup()
        errGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            errGroup.leave()
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        errGroup.wait()
        process.waitUntilExit()
        if let decoded = try? JSONDecoder().decode([String].self, from: outData), decoded.count == ops.count {
            return decoded
        }
        let msg = String(decoding: errData.isEmpty ? outData : errData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        throw Problem(msg.isEmpty ? "SFTP batch operation failed" : msg)
    }

    func runS3Batch(_ ops: [[String: Any]], register: ((Process) -> Void)? = nil) throws -> [S3BatchItemResult] {
        guard s3, !ops.isEmpty else { return [] }
        let dir = URL(fileURLWithPath: socket).deletingLastPathComponent()
        try loginLock.withLock {
            try privateFolder(dir)
            s3SessionDirs.insert(dir)
        }
        var payload = Data()
        for op in ops {
            payload.append(try JSONSerialization.data(withJSONObject: op))
            payload.append(0x0A)
        }
        let process = Process(), outPipe = Pipe(), errPipe = Pipe(), inPipe = Pipe()
        process.executableURL = binary
        process.arguments = flags + ["s3-batch", root]
        var env = ProcessInfo.processInfo.environment
        env["TF_WORKSPACE_SOCKET"] = socket
        process.environment = env
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()
        register?(process)
        try inPipe.fileHandleForWriting.write(contentsOf: payload)
        try inPipe.fileHandleForWriting.close()
        var errData = Data()
        let errGroup = DispatchGroup()
        errGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            errGroup.leave()
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        errGroup.wait()
        process.waitUntilExit()
        if let decoded = try? JSONDecoder().decode([S3BatchItemResult].self, from: outData), decoded.count == ops.count {
            return decoded
        }
        let msg = String(decoding: errData.isEmpty ? outData : errData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        throw Problem(msg.isEmpty ? "S3 batch operation failed" : msg)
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
