import Foundation
import Combine
import CryptoKit

struct Checkpoint: Codable {
    var pending: [Change]
    var partial = [String: String]()
}

enum Halt: Error { case paused, cancelled }

final class QueueModel: ObservableObject, @unchecked Sendable {
    @Published var rows = [Change]()
    @Published var labels = [UUID: String]()
    @Published var progress = [UUID: TransferProgress]()
    @Published var running = false
    @Published var status = "Ready"
    @Published var paused = false
    @Published var revision = 0
    let dir: URL
    private let lock = NSLock()
    private var checkpoint: Checkpoint
    private var stop: Halt?
    private var accepting = false
    private var lease: FileHandle?
    private var activeProcesses = Set<Process>()
    func claim() throws {
        let file = dir.appendingPathComponent("lock")
        let fd = Darwin.open(file.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Problem("Cannot open the transfer queue.") }
        lease = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Problem("Transfusion is already open.") }
    }

    private var file: URL { dir.appendingPathComponent("queue.json") }
    init(_ dir: URL) throws {
        self.dir = dir
        try privateFolder(dir)
        let file = dir.appendingPathComponent("queue.json")
        checkpoint = fm.fileExists(atPath: file.path) ? try JSONDecoder().decode(
            Checkpoint.self,
            from: Data(contentsOf: file)
        ) : Checkpoint(pending: [])
        rows = checkpoint.pending
        if !rows.isEmpty { paused = true; status = "Recovered queue · review before resuming" }
    }

    private func save() throws {
        try JSONEncoder().encode(checkpoint).write(to: file, options: .atomic)
    }

    func start(_ changes: [Change]) throws {
        let batch = UUID()
        let group = changes.map { item in var c = item; c.batch = batch; return c }
        try lock.withLock {
            if paused || (running && (!accepting || stop != nil)) {
                throw Problem("Wait for the active operation to settle or resume the queue.")
            }
            let prior = checkpoint
            checkpoint.pending += group
            do { try save() } catch { checkpoint = prior; throw error }
        }
        if running { rows += group }
        else { progress = [:]; labels = [:]; rows = group; resume() }
    }

    func resume() {
        guard !running else { return }
        lock.withLock { stop = nil; accepting = true }
        running = true; paused = false; status = "Transferring"
        DispatchQueue.global(qos: .userInitiated).async {
            var message = "Complete"
            do { try self.execute() }
            catch Halt.cancelled { message = "Cancelled" }
            catch Halt.paused { message = "Paused" }
            catch { message = error.localizedDescription }
            let cancelled = self.lock.withLock { self.accepting = false; return self.stop == .cancelled }
            if cancelled {
                self.discard()
                message = "Cancelled"
            }
            let remaining = !self.checkpoint.pending.isEmpty
            let result = message
            DispatchQueue.main.async {
                if cancelled {
                    self.progress = [:]
                    var labels = self.labels
                    for row in self.rows where labels[row.id] != "Done" { labels[row.id] = result }
                    self.labels = labels
                }
                self.status = result; self.running = false; self.paused = remaining; self.revision += 1
            }
        }
    }

    func pause() { lock.withLock { stop = .paused }; status = "Pausing at next safe boundary…" }
    func cancel() {
        if running {
            let procs = lock.withLock { () -> [Process] in
                stop = .cancelled
                return Array(activeProcesses)
            }
            for proc in procs where proc.isRunning { proc.terminate() }
            status = "Cancelling…"
        } else { discard(); progress = [:]; paused = false; rows = []; status = "Cancelled" }
    }

    private func trackProcess(_ process: Process) -> () -> Void {
        let shouldTerminate = lock.withLock { () -> Bool in
            activeProcesses.insert(process)
            return stop == .cancelled
        }
        if shouldTerminate && process.isRunning { process.terminate() }
        return { [weak self] in
            _ = self?.lock.withLock { self?.activeProcesses.remove(process) }
        }
    }

    private func runMonitored(_ work: (@escaping (Process) -> Void) throws -> Void) throws {
        var cleanups = [() -> Void]()
        defer { for cleanup in cleanups { cleanup() } }
        try work { process in
            cleanups.append(self.trackProcess(process))
        }
    }

    private func watchDirectoryBytes(_ directory: URL, prefix: String? = nil, report: @escaping (Int) -> Void) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
        timer.setEventHandler {
            var total = 0
            if let names = try? fm.contentsOfDirectory(atPath: directory.path) {
                for name in names {
                    if let prefix, !name.hasPrefix(prefix) { continue }
                    var st = stat()
                    if Darwin.lstat(directory.appendingPathComponent(name).path, &st) == 0,
                       (st.st_mode & S_IFMT) == S_IFREG
                    {
                        total += Int(st.st_size)
                    }
                }
            }
            if total > 0 { report(total) }
        }
        timer.resume()
        return timer
    }

    func discard() {
        for c in checkpoint.pending { try? fm.removeItem(at: dir.appendingPathComponent(c.id.uuidString)) }
        checkpoint = Checkpoint(pending: [])
        try? fm.removeItem(at: file)
    }

    private func check() throws { if let halt = lock.withLock({ stop }) { throw halt } }
    private func label(_ c: Change, _ text: String) {
        DispatchQueue.main.async {
            self.labels[c.id] = text
            if text == "Paused", self.progress[c.id]?.bytes != nil {
                self.progress[c.id]?.stopped = text
            } else if self.progress[c.id] != nil {
                self.progress[c.id] = nil
            }
        }
    }

    // Each worker samples its own phase. Keep disk-speed reads off the UI event queue.
    @discardableResult private func phase(_ c: Change, _ name: String, offset: Int? = nil) -> (Int) -> Void {
        guard c.size > chunk else {
            label(c, name)
            return { _ in }
        }
        let initial = TransferProgress(name, offset: offset)
        DispatchQueue.main.async { self.progress[c.id] = initial }
        var last = initial.started
        return { bytes in
            let now = ContinuousClock.now
            guard bytes == c.size || now - last >= .milliseconds(250)
                || self.lock.withLock({ self.stop != nil }) else { return }
            last = now
            var sample = initial
            sample.bytes = bytes
            let snapshot = sample
            DispatchQueue.main.async { self.progress[c.id] = snapshot }
        }
    }

    private func finish(_ c: Change) throws {
        let move = lock.withLock { checkpoint.pending.contains { $0.movedTo == c.target } }
        let stamp = move ? try c.target.fingerprint() : nil
        try lock.withLock {
            if let stamp, let index = checkpoint.pending.firstIndex(where: { $0.movedTo == c.target }) {
                checkpoint.pending[index].verifiedCopy = stamp
            }
            checkpoint.pending.removeAll { $0.id == c.id }
            checkpoint.partial[c.id.uuidString] = nil
            try save()
        }
        try? fm.removeItem(at: dir.appendingPathComponent(c.id.uuidString))
        label(c, "Done")
    }

    func execute() throws {
        while true {
            let group: [Change] = lock.withLock {
                guard let first = checkpoint.pending.first else { accepting = false; return [] }
                return Array(checkpoint.pending.prefix { $0.batch == first.batch })
            }
            if group.isEmpty { return }
            try executeGroup(group)
        }
    }

    private func executeGroup(_ all: [Change]) throws {
        for c in all where c.step == .mkdir {
            try check()
            try c.target.makeFolder()
            try finish(c)
        }
        let copies = all.filter { $0.source != nil }
        // Only independent writes run together. Deletions wait for every copy.
        for i in stride(from: 0, to: copies.count, by: 2) {
            try check()
            let pair = Array(copies[i ..< min(i + 2, copies.count)])
            let errors = Failures()
            DispatchQueue.concurrentPerform(iterations: pair.count) { j in
                let c = pair[j]
                do { try self.transfer(c); try self.finish(c) }
                catch { self.label(c, error is Halt ? "Paused" : "Failed"); errors.record(error) }
            }
            if let error = errors.first { throw error }
        }
        for c in all where c.destructive {
            try check()
            if !c.target.local, c.target.path == "/" { throw Problem("Cannot delete root") }
            if c.step == .delete {
                if let copy = c.movedTo {
                    guard let stamp = lock
                        .withLock({ checkpoint.pending.first { $0.id == c.id }?.verifiedCopy }),
                        try copy.fingerprint() == stamp
                    else { throw Problem("Moved copy changed or is missing. Kept the original.") }
                }
                try c.target.check(c.before)
            }
            try c.target.remove(folder: c.step == .rmdir)
            try finish(c)
        }
    }

    private func transfer(_ c: Change) throws {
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
            phase(c, "Uploading")
            try runMonitored { try b.write(from: a.url, register: $0) }
            try check()
            return
        }
        let id = c.id.uuidString
        let tmp = dir.appendingPathComponent(id)
        let part = tmp.appendingPathComponent("partial")
        let savedStamp = lock.withLock { checkpoint.partial[id] }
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
        if (a.local || (a.s3 && hasSavedPartial)), c.size > chunk {
            var offset = 0
            if let stamp = savedStamp, fm.fileExists(atPath: part.path) {
                phase(c, "Checking saved progress")
                if try digest(part) == stamp {
                    offset = try fm.attributesOfItem(atPath: part.path)[.size] as? Int ?? 0
                }
            }
            if offset == 0 { try Data().write(to: part) }
            var hash = try hasher(part)
            let out = try FileHandle(forWritingTo: part)
            defer { try? out.close() }
            try out.seekToEnd()
            let input: FileHandle? = a.local ? try FileHandle(forReadingFrom: a.url) : nil
            defer { try? input?.close() }
            if let input, offset > 0 { try input.seek(toOffset: UInt64(offset)) }
            let report = phase(c, a.s3 ? "Downloading" : "Copying", offset: offset)
            let stepSize = a.s3 ? resumeChunk : chunk
            var sinceCheckpoint = 0
            while offset < c.size {
                try check()
                let end = min(offset + stepSize, c.size)
                let data: Data
                if a.s3 {
                    let range = tmp.appendingPathComponent("range")
                    defer { try? fm.removeItem(at: range) }
                    try runMonitored {
                        try a.run(["read-range", a.address, range.path, "\(offset)-\(end - 1)", c.original ?? ""], register: $0)
                    }
                    data = try Data(contentsOf: range)
                } else {
                    data = try input?.read(upToCount: end - offset) ?? Data()
                }
                guard data.count == end - offset else { throw Problem("Short read. Retry transfer.") }
                try out.write(contentsOf: data)
                offset = end
                hash.update(data: data)
                sinceCheckpoint += data.count
                if sinceCheckpoint >= resumeChunk || offset == c.size || lock.withLock({ stop != nil }) {
                    sinceCheckpoint = 0
                    let stamp = Data(hash.finalize()).base64EncodedString()
                    try lock.withLock { checkpoint.partial[id] = stamp; try save() }
                }
                report(offset)
            }
            try out.synchronize()
            try check()
            if !a.s3, let original = c.original, !original.hasPrefix("local:") {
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
            if let original = c.original {
                guard try a.matches(original, size: c.size) else { throw Problem("Source changed during copy") }
            }
        }
        phase(c, "Checking destination")
        try b.check(c.before)
        phase(c, b.local ? "Saving" : "Uploading")
        try runMonitored { try b.write(from: stageFile, register: $0) }
    }
}

private final class Failures: @unchecked Sendable {
    private let lock = NSLock()
    var first: Error?
    func record(_ e: Error) { lock.withLock { if first == nil { first = e } } }
}
