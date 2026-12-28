import Foundation

let fm = FileManager.default
let binary = Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("transfusion")
let support = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Transfusion")
let chunk = 8 * 1024 * 1024
let resumeChunk = 64 * 1024 * 1024

struct Problem: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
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
