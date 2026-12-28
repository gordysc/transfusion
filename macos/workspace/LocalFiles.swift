import CryptoKit
import Foundation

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
