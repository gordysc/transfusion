import CryptoKit
import Foundation

/// Carries out one change at a time, with resume and progress for large files.
extension QueueModel {
    func transfer(_ c: Change) throws {
        guard let a = c.source else { throw Problem("Missing source") }
        let b = c.target
        phase(c, "Checking source")
        if let original = c.original {
            guard try a.matches(original, size: c.size)
            else { throw Problem("Source changed. Refresh and preview again: " + a.address) }
        }
        phase(c, "Checking destination")
        try b.check(c.before)
        if c.step == .move {
            phase(c, a.local ? "Moving" : "Server move")
            if a.local { try fm.moveItem(at: a.url, to: b.url) }
            else { try runMonitored { try a.run(["move-file", a.address, b.address], register: $0) } }
            return
        }
        if c.direct {
            phase(c, "Server copy")
            try runMonitored { try a.run(["clone-file", a.address, b.address], register: $0) }
            return
        }
        // Upload local files directly without copying gigabytes into a temporary staging folder.
        if a.local && !b.local {
            try check()
            try write(c, from: a.url, name: "Uploading")
            try check()
            return
        }
        let id = c.id.uuidString
        let tmp = dir.appendingPathComponent(id)
        let part = tmp.appendingPathComponent("partial")
        let savedStamp = lock.withLock { partial[id] }
        let hasSavedPartial = savedStamp != nil && fm.fileExists(atPath: part.path)
        // Fast path: APFS copy-on-write clone for fresh local-to-local copies on the same volume.
        if a.local && b.local && !hasSavedPartial {
            try check()
            phase(c, "Copying")
            if cloneLocal(a.url, to: b.url) { return }
        }
        // Decide where to stage: keep cross-volume downloads in the destination folder so the final swap is O(1).
        let stageInDest = !hasSavedPartial && !a.local && b.local && !sameVolume(dir, b.parent.url)
        let stageFile: URL
        let stageDir: URL
        let stagePrefix: String?
        if stageInDest {
            stageDir = b.parent.url
            stagePrefix = ".transfusion-\(id)."
            stageFile = stageDir.appendingPathComponent(".transfusion-\(id).part")
        } else {
            try privateFolder(tmp)
            stageDir = tmp
            stagePrefix = nil
            stageFile = part
        }
        defer {
            if stageInDest {
                if let names = try? fm.contentsOfDirectory(atPath: stageDir.path) {
                    for name in names where name.hasPrefix(".transfusion-\(id).") {
                        try? fm.removeItem(at: stageDir.appendingPathComponent(name))
                    }
                }
            }
        }
        let resumable = a.s3 || a.sftp
        if (a.local || (resumable && hasSavedPartial)), c.size > chunk {
            var offset = 0
            var hash = SHA256()
            if let stamp = savedStamp, fm.fileExists(atPath: part.path) {
                phase(c, "Checking saved progress")
                var st = stat()
                let savedSize = Darwin.lstat(part.path, &st) == 0 ? Int(st.st_size) : 0
                if savedSize > 0, savedSize <= c.size {
                    let savedHash = try hasher(part)
                    if Data(savedHash.finalize()).base64EncodedString() == stamp {
                        offset = savedSize
                        hash = savedHash
                    }
                }
            }
            if offset == 0 {
                try Data().write(to: part)
                hash = SHA256()
            }
            let out = try FileHandle(forWritingTo: part)
            defer { try? out.close() }
            try out.seekToEnd()
            let input: FileHandle? = a.local ? try FileHandle(forReadingFrom: a.url) : nil
            defer { try? input?.close() }
            if let input, offset > 0 { try input.seek(toOffset: UInt64(offset)) }
            let report = phase(c, resumable ? "Downloading" : "Copying", offset: offset)
            let stepSize = resumable ? resumeChunk : chunk
            var sinceCheckpoint = 0
            var unsynced = 0
            do {
                while offset < c.size {
                    try check()
                    let end = min(offset + stepSize, c.size)
                    let expectedLen = end - offset
                    try autoreleasepool {
                        let data: Data
                        if resumable {
                            let range = tmp.appendingPathComponent("range")
                            defer { try? fm.removeItem(at: range) }
                            try runMonitored {
                                try a.run(["read-range", a.address, range.path, "\(offset)-\(end - 1)", c.original ?? ""], register: $0)
                            }
                            data = try Data(contentsOf: range)
                        } else {
                            data = try input?.read(upToCount: expectedLen) ?? Data()
                        }
                        guard data.count == expectedLen else { throw Problem("Short read. Retry transfer.") }
                        try out.write(contentsOf: data)
                        hash.update(data: data)
                    }
                    offset = end
                    sinceCheckpoint += expectedLen
                    unsynced += expectedLen
                    if sinceCheckpoint >= resumeChunk || offset == c.size || lock.withLock({ stop != nil }) {
                        if unsynced > 0 {
                            try out.synchronize()
                            unsynced = 0
                        }
                        sinceCheckpoint = 0
                        let stamp = Data(hash.finalize()).base64EncodedString()
                        try lock.withLock {
                            partial[id] = stamp
                            try appendJournalLocked([JournalRecord(op: "p", id: id, val: stamp)])
                        }
                    }
                    report(offset)
                }
                if unsynced > 0 {
                    try out.synchronize()
                    unsynced = 0
                }
            } catch {
                if unsynced > 0 { try? out.synchronize() }
                throw error
            }
            try check()
            if !resumable, let original = c.original, !original.hasPrefix("local:") {
                let finalDigest = Data(hash.finalize()).base64EncodedString()
                guard finalDigest == original else { throw Problem("Source changed during copy") }
            } else if let original = c.original {
                guard try a.matches(original, size: c.size) else { throw Problem("Source changed during copy") }
            }
        } else {
            let report = phase(c, a.local ? "Copying" : "Downloading")
            try? fm.removeItem(at: stageFile)
            let timer: DispatchSourceTimer? = (!a.local && c.size > chunk)
                ? watchDirectoryBytes(stageDir, prefix: stagePrefix, report: report)
                : nil
            defer { timer?.cancel() }
            try runMonitored { try a.read(to: stageFile, register: $0) }
            timer?.cancel()
            report(c.size)
            try check()
            phase(c, "Verifying")
            if !a.local && c.size > 0 {
                var st = stat()
                guard Darwin.lstat(stageFile.path, &st) == 0, Int(st.st_size) == c.size else {
                    throw Problem("Source changed during copy")
                }
            }
            if let original = c.original {
                guard try a.matches(original, size: c.size) else { throw Problem("Source changed during copy") }
            }
        }
        phase(c, "Checking destination")
        try b.check(c.before)
        try write(c, from: stageFile, name: b.local ? "Saving" : "Uploading")
    }

    /// Writes a local file to the destination of a change and shows how much has been sent.
    /// - Parameters:
    ///   - c: The change to carry out. Its target receives the file.
    ///   - file: The local file to send: the source itself, or a staged copy of it.
    ///   - name: The phase to show in the transfer row.
    /// - Throws: A `Problem` when the write fails.
    func write(_ c: Change, from file: URL, name: String) throws {
        let report = phase(c, name)
        var stop: (() -> Void)?
        // `defer` runs when the method ends, also after an error. `stop?()` does nothing while `stop`
        // is still `nil`, which is the case for a local write because it starts no process.
        defer { stop?() }
        try runMonitored { track in
            try c.target.write(from: file) { process in
                track(process)
                // Small files show no progress, so do not measure them.
                if c.size > chunk { stop = UploadProbe(file: file, process: process)?.watch(report) }
            }
        }
    }
}
