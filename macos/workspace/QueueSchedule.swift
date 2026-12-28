import Foundation

/// Decides the order in which queued changes run and which of them run together.
extension QueueModel {
    func execute() throws {
        while true {
            let group = lock.withLock { nextBatchLocked() }
            if group.isEmpty { return }
            try executeGroup(group)
        }
    }

    private struct StoreKey: Hashable {
        let root: String
        let flags: [String]
        let session: UUID
    }

    private func runParallel(
        _ items: [Change],
        maxWorkers: Int = 4,
        errors: Failures? = nil,
        work: @escaping (Change) throws -> Void
    ) throws {
        guard !items.isEmpty else { return }
        if items.count == 1 {
            let c = items[0]
            do {
                try check()
                try work(c)
            } catch {
                label(c, error is Halt ? "Paused" : "Failed")
                if let errors { errors.record(error); return }
                throw error
            }
            return
        }
        let workers = min(maxWorkers, items.count)
        let cursorLock = NSLock()
        var nextIndex = 0
        let localErrors = errors ?? Failures()
        DispatchQueue.concurrentPerform(iterations: workers) { _ in
            while true {
                if localErrors.hasError || self.lock.withLock({ self.stop != nil }) { return }
                let idx: Int? = cursorLock.withLock {
                    guard nextIndex < items.count else { return nil }
                    let i = nextIndex
                    nextIndex += 1
                    return i
                }
                guard let i = idx else { return }
                let c = items[i]
                do {
                    try self.check()
                    try work(c)
                } catch {
                    self.label(c, error is Halt ? "Paused" : "Failed")
                    localErrors.record(error)
                    return
                }
            }
        }
        if errors == nil {
            if let error = localErrors.first { throw error }
            try check()
        }
    }

    func verifyMoveCopy(_ c: Change) throws {
        if let copy = c.movedTo {
            guard let stamp = lock.withLock({ pendingByID[c.id]?.verifiedCopy }),
                  try copy.fingerprint() == stamp
            else { throw Problem("Moved copy changed or is missing. Kept the original.") }
        }
    }

    /// Deletes files that already passed their checks, many per command, and finishes each deleted change.
    ///
    /// A file that cannot be deleted is marked as failed and recorded, and the others continue. If a whole
    /// command fails, the remaining files are left alone.
    /// - Parameters:
    ///   - verified: The changes whose targets are safe to delete.
    ///   - anchor: Any target on the server. It supplies the connection for the whole command.
    ///   - maxItems: The most files to delete in one command.
    ///   - maxBytes: The most bytes of addresses to put in one command.
    ///   - errors: Collects the failures. It is a class, so the caller sees what is added here.
    /// - Throws: `Halt` when the user pauses or cancels. Every other error goes to `errors`.
    func deleteVerified(
        _ verified: [Change],
        anchor: Place,
        maxItems: Int,
        maxBytes: Int,
        errors: Failures
    ) throws {
        var cursor = 0
        while cursor < verified.count {
            try check()
            // Take as many files as fit in one command line. The first file always goes in, even when
            // it is over `maxBytes`, so the loop always moves on.
            let start = cursor
            var argBytes = 32
            while cursor < verified.count && (cursor - start) < maxItems {
                let itemBytes = verified[cursor].target.address.utf8.count + 2
                if cursor > start && argBytes + itemBytes > maxBytes { break }
                argBytes += itemBytes
                cursor += 1
            }
            let chunk = Array(verified[start ..< cursor])
            if chunk.count == 1 {
                let c = chunk[0]
                do {
                    // `$0` is the closure's first argument: a function that registers the process, so that
                    // `cancel()` can stop it.
                    try runMonitored { try c.target.run(["remove-file", c.target.address], register: $0) }
                    try check()
                    try finish(c)
                } catch {
                    // Cancelling stops the process, which then reports a failure. Look for that before
                    // blaming the file.
                    if let halt = lock.withLock({ stop }) { throw halt }
                    label(c, "Failed")
                    errors.record(error)
                }
                continue
            }
            do {
                // `runMonitored` returns nothing, so its closure hands the result back through `report`.
                var report = BatchReport(completed: 0, failures: [])
                try runMonitored { track in
                    report = try anchor.runBatch(["remove-file"] + chunk.map(\.target.address), register: track)
                }
                if let halt = lock.withLock({ stop }) { throw halt }
                var failedByIdx = [Int: String]()
                for f in report.failures { failedByIdx[f.index] = f.message }
                for (idx, c) in chunk.enumerated() {
                    if let msg = failedByIdx[idx] {
                        label(c, "Failed")
                        errors.record(Problem(msg))
                    } else {
                        try finish(c)
                    }
                }
            } catch let halt as Halt {
                // `catch` clauses are tried in order. This one matches only a pause or cancel, and the
                // plain `catch` below takes every other error.
                throw halt
            } catch {
                if let halt = lock.withLock({ stop }) { throw halt }
                for c in chunk { label(c, "Failed") }
                errors.record(error)
                break
            }
        }
    }

    private func executeGroup(_ all: [Change]) throws {
        let sftpBatchAllowed = ProcessInfo.processInfo.environment["TF_SFTP_LEGACY"] != "1"

        // Phase 1: create directories in depth order (shallower first), batched for SFTP, parallel for other remotes.
        let mkdirs = all.filter { $0.step == .mkdir }
        if !mkdirs.isEmpty {
            let byDepth = Dictionary(grouping: mkdirs) { pathDepth($0.target.path) }
            for depth in byDepth.keys.sorted() {
                let level = byDepth[depth] ?? []
                var sftpGroups = [StoreKey: [Change]]()
                var sftpOrder = [StoreKey]()
                var nonBatched = [Change]()
                for c in level {
                    if sftpBatchAllowed && c.target.sftp && !c.target.hasSftpGlob && c.target.address.utf8.count <= 1900 {
                        let key = StoreKey(root: c.target.root, flags: c.target.flags, session: c.target.session)
                        if sftpGroups[key] == nil { sftpOrder.append(key) }
                        sftpGroups[key, default: []].append(c)
                    } else {
                        nonBatched.append(c)
                    }
                }
                let mkdirErrors = Failures()
                for key in sftpOrder {
                    let group = sftpGroups[key] ?? []
                    if group.count >= 2 {
                        try executeSftpDirOpBatch(group, op: "mkdir", errors: mkdirErrors)
                    } else {
                        nonBatched.append(contentsOf: group)
                    }
                }
                if !nonBatched.isEmpty {
                    let workers = nonBatched.allSatisfy(\.target.local) ? 1 : 4
                    try runParallel(nonBatched, maxWorkers: workers, errors: mkdirErrors) { c in
                        try c.target.makeFolder()
                        try self.finish(c)
                    }
                }
                if let error = mkdirErrors.first { throw error }
                try check()
            }
        }

        // Phase 2: independent writes run together; small-file SFTP and S3 transfers batch.
        let copies = all.filter { $0.source != nil }
        if !copies.isEmpty {
            var sftpUploadGroups = [StoreKey: [Change]]()
            var sftpUploadOrder = [StoreKey]()
            var sftpDownloadGroups = [StoreKey: [Change]]()
            var sftpDownloadOrder = [StoreKey]()
            var s3Uploads = [StoreKey: [Change]]()
            var s3UploadOrder = [StoreKey]()
            var s3Downloads = [StoreKey: [Change]]()
            var s3DownloadOrder = [StoreKey]()
            var nonBatched = [Change]()
            var seenS3BatchTargets = Set<String>()

            for c in copies {
                if isEligibleSftpUpload(c) {
                    let key = StoreKey(root: c.target.root, flags: c.target.flags, session: c.target.session)
                    if sftpUploadGroups[key] == nil { sftpUploadOrder.append(key) }
                    sftpUploadGroups[key, default: []].append(c)
                } else if isEligibleSftpDownload(c), let a = c.source {
                    let key = StoreKey(root: a.root, flags: a.flags, session: a.session)
                    if sftpDownloadGroups[key] == nil { sftpDownloadOrder.append(key) }
                    sftpDownloadGroups[key, default: []].append(c)
                } else if let src = c.source,
                          c.step != .move,
                          !c.direct,
                          c.size <= s3SmallBatchMaxBytes,
                          lock.withLock({ partial[c.id.uuidString] == nil }),
                          src.local && c.target.s3 {
                    let targetKey = "U|" + c.target.address
                    if seenS3BatchTargets.insert(targetKey).inserted {
                        let key = StoreKey(root: c.target.root, flags: c.target.flags, session: c.target.session)
                        if s3Uploads[key] == nil { s3UploadOrder.append(key) }
                        s3Uploads[key, default: []].append(c)
                    } else {
                        nonBatched.append(c)
                    }
                } else if let src = c.source,
                          c.step != .move,
                          !c.direct,
                          c.size <= s3SmallBatchMaxBytes,
                          lock.withLock({ partial[c.id.uuidString] == nil }),
                          src.s3 && c.target.local {
                    let targetKey = "D|" + c.target.path
                    if seenS3BatchTargets.insert(targetKey).inserted {
                        let key = StoreKey(root: src.root, flags: src.flags, session: src.session)
                        if s3Downloads[key] == nil { s3DownloadOrder.append(key) }
                        s3Downloads[key, default: []].append(c)
                    } else {
                        nonBatched.append(c)
                    }
                } else {
                    nonBatched.append(c)
                }
            }

            let copyErrors = Failures()
            for key in sftpUploadOrder {
                let group = sftpUploadGroups[key] ?? []
                if group.count >= 2 {
                    try executeSftpUploadBatch(group, errors: copyErrors)
                } else {
                    nonBatched.append(contentsOf: group)
                }
            }
            for key in sftpDownloadOrder {
                let group = sftpDownloadGroups[key] ?? []
                if group.count >= 2 {
                    try executeSftpDownloadBatch(group, errors: copyErrors)
                } else {
                    nonBatched.append(contentsOf: group)
                }
            }
            for key in s3UploadOrder {
                let group = s3Uploads[key] ?? []
                if group.count >= 2 {
                    try executeS3UploadBatch(group, errors: copyErrors)
                } else {
                    nonBatched.append(contentsOf: group)
                }
            }
            for key in s3DownloadOrder {
                let group = s3Downloads[key] ?? []
                if group.count >= 2 {
                    try executeS3DownloadBatch(group, errors: copyErrors)
                } else {
                    nonBatched.append(contentsOf: group)
                }
            }
            if !nonBatched.isEmpty {
                try runParallel(nonBatched, errors: copyErrors) { c in
                    try self.transfer(c)
                    try self.finish(c)
                }
            }
            if let error = copyErrors.first { throw error }
            try check()
        }

        // Phase 3: file deletions (batched for S3 & SFTP, parallel 4 workers for others).
        let deletes = all.filter { $0.step == .delete }
        if !deletes.isEmpty {
            for c in deletes {
                if !c.target.local, c.target.path == "/" || c.target.path == "/~" {
                    throw Problem("Cannot delete root")
                }
            }
            var s3Groups = [StoreKey: [Change]]()
            var s3Order = [StoreKey]()
            var sftpGroups = [StoreKey: [Change]]()
            var sftpOrder = [StoreKey]()
            var nonBatched = [Change]()

            for c in deletes {
                if c.target.s3 {
                    let key = StoreKey(root: c.target.root, flags: c.target.flags, session: c.target.session)
                    if s3Groups[key] == nil { s3Order.append(key) }
                    s3Groups[key, default: []].append(c)
                } else if c.target.sftp && !c.target.hasSftpGlob && c.target.address.utf8.count <= 1900 {
                    let key = StoreKey(root: c.target.root, flags: c.target.flags, session: c.target.session)
                    if sftpGroups[key] == nil { sftpOrder.append(key) }
                    sftpGroups[key, default: []].append(c)
                } else {
                    nonBatched.append(c)
                }
            }

            let deleteErrors = Failures()
            for key in s3Order {
                let group = s3Groups[key] ?? []
                if group.count >= 2 {
                    try executeS3DeleteBatch(group, errors: deleteErrors)
                } else {
                    nonBatched.append(contentsOf: group)
                }
            }
            for key in sftpOrder {
                let group = sftpGroups[key] ?? []
                if group.count >= 2 {
                    try executeSftpDeleteBatch(group, errors: deleteErrors)
                } else {
                    nonBatched.append(contentsOf: group)
                }
            }
            if !nonBatched.isEmpty {
                let workers = nonBatched.allSatisfy(\.target.local) ? 1 : 4
                try runParallel(nonBatched, maxWorkers: workers, errors: deleteErrors) { c in
                    try self.verifyMoveCopy(c)
                    try c.target.check(c.before)
                    try c.target.remove(folder: false)
                    try self.finish(c)
                }
            }
            if let error = deleteErrors.first { throw error }
            try check()
        }

        // Phase 4: remove empty folders in reverse depth order (deepest first), batched for SFTP, parallel for other remotes.
        let rmdirs = all.filter { $0.step == .rmdir }
        if !rmdirs.isEmpty {
            for c in rmdirs {
                if !c.target.local, c.target.path == "/" || c.target.path == "/~" {
                    throw Problem("Cannot delete root")
                }
            }
            let byDepth = Dictionary(grouping: rmdirs) { pathDepth($0.target.path) }
            for depth in byDepth.keys.sorted(by: >) {
                let level = byDepth[depth] ?? []
                var sftpGroups = [StoreKey: [Change]]()
                var sftpOrder = [StoreKey]()
                var nonBatched = [Change]()
                for c in level {
                    if sftpBatchAllowed && c.target.sftp && !c.target.hasSftpGlob && c.target.address.utf8.count <= 1900 {
                        let key = StoreKey(root: c.target.root, flags: c.target.flags, session: c.target.session)
                        if sftpGroups[key] == nil { sftpOrder.append(key) }
                        sftpGroups[key, default: []].append(c)
                    } else {
                        nonBatched.append(c)
                    }
                }
                let rmdirErrors = Failures()
                for key in sftpOrder {
                    let group = sftpGroups[key] ?? []
                    if group.count >= 2 {
                        try executeSftpDirOpBatch(group, op: "remove-empty", errors: rmdirErrors)
                    } else {
                        nonBatched.append(contentsOf: group)
                    }
                }
                if !nonBatched.isEmpty {
                    let workers = nonBatched.allSatisfy(\.target.local) ? 1 : 4
                    try runParallel(nonBatched, maxWorkers: workers, errors: rmdirErrors) { c in
                        try c.target.remove(folder: true)
                        try self.finish(c)
                    }
                }
                if let error = rmdirErrors.first { throw error }
                try check()
            }
        }
    }
}

final class Failures: @unchecked Sendable {
    private let lock = NSLock()
    var first: Error?
    var hasError: Bool { lock.withLock { first != nil } }
    func record(_ e: Error) { lock.withLock { if first == nil { first = e } } }
}
