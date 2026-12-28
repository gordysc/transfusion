import CryptoKit
import Foundation
import Observation

struct Checkpoint: Codable {
    var pending: [Change]
    var partial = [String: String]()
}

struct JournalRecord: Codable {
    let op: String // "b" = base snapshot hash, "p" = partial, "v" = verified copy, "f" = finish
    let id: String?
    let val: String?
}

enum Halt: Error { case paused, cancelled }

let sftpBatchMaxFileSize = 2 * 1024 * 1024
let sftpTransferBatchSize = 64

func pathDepth(_ path: String) -> Int {
    path.split(separator: "/").count
}

@Observable
final class TransferRowState: Identifiable {
    let change: Change
    var id: UUID { change.id }
    var progress: TransferProgress?
    var label: String?

    init(change: Change, progress: TransferProgress? = nil, label: String? = nil) {
        self.change = change
        self.progress = progress
        self.label = label
    }
}

@Observable
final class QueueModel: @unchecked Sendable {
    var rowStates = [TransferRowState]()
    var rows: [Change] { rowStates.map(\.change) }
    var running = false
    var status = "Ready"
    var paused = false
    var revision = 0
    private(set) var multipleProgress = false

    let dir: URL
    @ObservationIgnored let lock = NSLock()
    @ObservationIgnored private var pendingOrder = [UUID]()
    @ObservationIgnored private var pendingHead = 0
    @ObservationIgnored var pendingByID = [UUID: Change]()
    @ObservationIgnored var movedByTarget = [Place: [UUID]]()
    @ObservationIgnored var partial = [String: String]()
    @ObservationIgnored private var snapshotHash = ""
    @ObservationIgnored private var journalHandle: FileHandle?
    @ObservationIgnored var stop: Halt?
    @ObservationIgnored private var accepting = false
    @ObservationIgnored private var lease: FileHandle?
    @ObservationIgnored private var activeProcesses = Set<Process>()
    @ObservationIgnored private var rowStateMap = [UUID: TransferRowState]()
    @ObservationIgnored private var activeProgressIDs = Set<UUID>()
    @ObservationIgnored private var pendingLabels = [UUID: String]()
    @ObservationIgnored private var labelFlushScheduled = false
    @ObservationIgnored private var lastLabelFlush: ContinuousClock.Instant?
    @ObservationIgnored var onProgressSample: ((UUID, TransferProgress) -> Void)?

    var hasActiveProgress: Bool { !activeProgressIDs.isEmpty }

    func rowState(for id: UUID) -> TransferRowState? { rowStateMap[id] }
    func progress(for id: UUID) -> TransferProgress? { rowStateMap[id]?.progress }
    func label(for id: UUID) -> String? { rowStateMap[id]?.label }

    deinit {
        try? journalHandle?.close()
    }

    func claim() throws {
        let file = dir.appendingPathComponent("lock")
        let fd = Darwin.open(file.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Problem("Cannot open the transfer queue.") }
        lease = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Problem("Transfusion is already open.") }
    }

    private var file: URL { dir.appendingPathComponent("queue.json") }
    private var journalFile: URL { dir.appendingPathComponent("queue.journal") }

    init(_ dir: URL) throws {
        self.dir = dir
        try privateFolder(dir)
        var checkpoint = Checkpoint(pending: [])
        if fm.fileExists(atPath: file.path) {
            let data = try Data(contentsOf: file)
            snapshotHash = Data(SHA256.hash(data: data)).base64EncodedString()
            checkpoint = try JSONDecoder().decode(Checkpoint.self, from: data)
        }
        var replayed = false
        if fm.fileExists(atPath: journalFile.path) {
            let jdata = try Data(contentsOf: journalFile)
            let lines = jdata.split(separator: 0x0A, omittingEmptySubsequences: true)
            let decoder = JSONDecoder()
            var indexByID = [UUID: Int](minimumCapacity: checkpoint.pending.count)
            for (i, c) in checkpoint.pending.enumerated() { indexByID[c.id] = i }
            var finished = Set<UUID>()
            var validBase = true
            var first = true
            for slice in lines {
                guard let rec = try? decoder.decode(JournalRecord.self, from: Data(slice)) else {
                    // Stop cleanly on a truncated/corrupt trailing record from an interrupted write.
                    break
                }
                if first {
                    first = false
                    if rec.op == "b" {
                        if rec.val != snapshotHash {
                            validBase = false
                            break
                        }
                        continue
                    }
                }
                switch rec.op {
                case "p":
                    if let id = rec.id, let val = rec.val { checkpoint.partial[id] = val }
                case "v":
                    if let idStr = rec.id, let uuid = UUID(uuidString: idStr),
                       let val = rec.val, let idx = indexByID[uuid]
                    {
                        checkpoint.pending[idx].verifiedCopy = val
                    }
                case "f":
                    if let idStr = rec.id, let uuid = UUID(uuidString: idStr) {
                        finished.insert(uuid)
                        checkpoint.partial.removeValue(forKey: idStr)
                    }
                default:
                    break
                }
            }
            if !validBase {
                try? fm.removeItem(at: journalFile)
            } else {
                replayed = true
                if !finished.isEmpty {
                    checkpoint.pending.removeAll { finished.contains($0.id) }
                }
            }
        }
        loadCheckpointLocked(checkpoint)
        if replayed {
            try? saveSnapshotLocked()
        }
        replaceRows(checkpoint.pending)
        if !rowStates.isEmpty { paused = true; status = "Recovered queue · review before resuming" }
    }

    func replaceRows(_ changes: [Change]) {
        activeProgressIDs.removeAll()
        if multipleProgress { multipleProgress = false }
        var map = [UUID: TransferRowState](minimumCapacity: changes.count)
        var list = [TransferRowState]()
        list.reserveCapacity(changes.count)
        for c in changes {
            let state = TransferRowState(change: c)
            list.append(state)
            map[c.id] = state
        }
        rowStateMap = map
        rowStates = list
    }

    private func appendRows(_ changes: [Change]) {
        var additions = [TransferRowState]()
        additions.reserveCapacity(changes.count)
        for c in changes {
            let state = TransferRowState(change: c)
            additions.append(state)
            rowStateMap[c.id] = state
        }
        rowStates += additions
    }

    private func applyProgressOnMain(_ id: UUID, _ value: TransferProgress?) {
        guard let row = rowStateMap[id] else { return }
        row.progress = value
        if let value {
            activeProgressIDs.insert(id)
            onProgressSample?(id, value)
        } else {
            activeProgressIDs.remove(id)
        }
        let multi = activeProgressIDs.count > 1
        if multipleProgress != multi { multipleProgress = multi }
    }

    private func applyLabelOnMain(_ id: UUID, _ text: String) {
        guard let row = rowStateMap[id] else { return }
        row.label = text
        if text == "Paused", row.progress?.bytes != nil {
            row.progress?.stopped = text
        } else if row.progress != nil {
            applyProgressOnMain(id, nil)
        }
    }

    private func flushPendingLabelsOnMain() {
        let batch: [UUID: String] = lock.withLock {
            labelFlushScheduled = false
            lastLabelFlush = ContinuousClock.now
            let copy = pendingLabels
            pendingLabels.removeAll(keepingCapacity: true)
            return copy
        }
        for (id, text) in batch {
            applyLabelOnMain(id, text)
        }
    }

    private func loadCheckpointLocked(_ checkpoint: Checkpoint) {
        pendingOrder = checkpoint.pending.map(\.id)
        pendingHead = 0
        pendingByID = Dictionary(minimumCapacity: checkpoint.pending.count)
        movedByTarget = [:]
        for c in checkpoint.pending {
            pendingByID[c.id] = c
            if let target = c.movedTo {
                movedByTarget[target, default: []].append(c.id)
            }
        }
        partial = checkpoint.partial
    }

    private func currentPendingLocked() -> [Change] {
        var result = [Change]()
        result.reserveCapacity(pendingByID.count)
        for i in pendingHead ..< pendingOrder.count {
            if let c = pendingByID[pendingOrder[i]] { result.append(c) }
        }
        return result
    }

    private func saveSnapshotLocked(appending extra: [Change] = []) throws {
        let pending = extra.isEmpty ? currentPendingLocked() : currentPendingLocked() + extra
        let data = try JSONEncoder().encode(Checkpoint(pending: pending, partial: partial))
        try data.write(to: file, options: .atomic)
        snapshotHash = Data(SHA256.hash(data: data)).base64EncodedString()
        try? journalHandle?.close()
        journalHandle = nil
        try? fm.removeItem(at: journalFile)
        if !extra.isEmpty || pendingHead > 0 {
            loadCheckpointLocked(Checkpoint(pending: pending, partial: partial))
        }
    }

    func appendJournalLocked(_ records: [JournalRecord]) throws {
        guard !records.isEmpty else { return }
        var toWrite = records
        if journalHandle == nil {
            let fd = Darwin.open(journalFile.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw Problem("Cannot open the transfer journal.") }
            var st = stat()
            if fstat(fd, &st) == 0, st.st_size == 0 {
                toWrite.insert(JournalRecord(op: "b", id: nil, val: snapshotHash), at: 0)
            }
            journalHandle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        }
        let encoder = JSONEncoder()
        var buffer = Data()
        buffer.reserveCapacity(toWrite.count * 80)
        for rec in toWrite {
            buffer.append(try encoder.encode(rec))
            buffer.append(0x0A)
        }
        try journalHandle!.write(contentsOf: buffer)
    }

    func start(_ changes: [Change]) throws {
        let batch = UUID()
        let group = changes.map { item in var c = item; c.batch = batch; return c }
        try lock.withLock {
            if paused || (running && (!accepting || stop != nil)) {
                throw Problem("Wait for the active operation to settle or resume the queue.")
            }
            try saveSnapshotLocked(appending: group)
        }
        if running { appendRows(group) }
        else {
            lock.withLock { pendingLabels.removeAll() }
            replaceRows(group)
            resume()
        }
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
            let (cancelled, remaining) = self.lock.withLock { () -> (Bool, Bool) in
                self.accepting = false
                return (self.stop == .cancelled, !self.pendingByID.isEmpty)
            }
            if cancelled {
                self.discard()
                message = "Cancelled"
            }
            let stillRemaining = cancelled ? false : remaining
            let result = message
            DispatchQueue.main.async {
                self.flushPendingLabelsOnMain()
                if cancelled {
                    self.activeProgressIDs.removeAll()
                    if self.multipleProgress { self.multipleProgress = false }
                    for row in self.rowStates {
                        if row.progress != nil { row.progress = nil }
                        if row.label != "Done" { row.label = result }
                    }
                }
                self.status = result; self.running = false; self.paused = stillRemaining; self.revision += 1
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
        } else {
            discard()
            lock.withLock { pendingLabels.removeAll() }
            replaceRows([])
            paused = false
            status = "Cancelled"
        }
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

    func runMonitored(_ work: (@escaping (Process) -> Void) throws -> Void) throws {
        var cleanups = [() -> Void]()
        defer { for cleanup in cleanups { cleanup() } }
        try work { process in
            cleanups.append(self.trackProcess(process))
        }
    }

    func watchDirectoryBytes(_ directory: URL, prefix: String? = nil, report: @escaping (Int) -> Void) -> DispatchSourceTimer {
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
        let ids: [UUID] = lock.withLock {
            try? journalHandle?.close()
            journalHandle = nil
            let pendingIDs = Array(pendingByID.keys)
            pendingOrder = []
            pendingHead = 0
            pendingByID = [:]
            movedByTarget = [:]
            partial = [:]
            snapshotHash = ""
            try? fm.removeItem(at: file)
            try? fm.removeItem(at: journalFile)
            return pendingIDs
        }
        for id in ids { try? fm.removeItem(at: dir.appendingPathComponent(id.uuidString)) }
    }

    func check() throws { if let halt = lock.withLock({ stop }) { throw halt } }

    // Coalesce rapid small-file label bursts (~30 Hz max) while keeping idle updates immediate.
    func label(_ c: Change, _ text: String) {
        let delay: DispatchTimeInterval? = lock.withLock {
            pendingLabels[c.id] = text
            if labelFlushScheduled { return nil }
            labelFlushScheduled = true
            let now = ContinuousClock.now
            if let last = lastLabelFlush, now - last < .milliseconds(33) {
                return .milliseconds(33)
            }
            return .milliseconds(0)
        }
        guard let delay else { return }
        if case .milliseconds(0) = delay {
            DispatchQueue.main.async { self.flushPendingLabelsOnMain() }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self.flushPendingLabelsOnMain() }
        }
    }

    // Each worker samples its own phase. Keep disk-speed reads off the UI event queue.
    @discardableResult func phase(_ c: Change, _ name: String, offset: Int? = nil) -> (Int) -> Void {
        guard c.size > chunk else {
            label(c, name)
            return { _ in }
        }
        let initial = TransferProgress(name, offset: offset)
        DispatchQueue.main.async { self.applyProgressOnMain(c.id, initial) }
        var last = initial.started
        return { bytes in
            let now = ContinuousClock.now
            guard bytes == c.size || now - last >= .milliseconds(250)
                || self.lock.withLock({ self.stop != nil }) else { return }
            last = now
            var sample = initial
            sample.bytes = bytes
            let snapshot = sample
            DispatchQueue.main.async { self.applyProgressOnMain(c.id, snapshot) }
        }
    }

    let s3SmallBatchMaxBytes = 2 * 1024 * 1024
    let s3SmallBatchChunkSize = 64

    func finish(_ c: Change, knownStamp: String? = nil) throws {
        let movedIDs = lock.withLock { movedByTarget[c.target] ?? [] }
        let stamp: String?
        if movedIDs.isEmpty {
            stamp = nil
        } else if let knownStamp, !knownStamp.isEmpty {
            stamp = knownStamp
        } else {
            stamp = try c.target.fingerprint()
        }
        try lock.withLock {
            var records = [JournalRecord]()
            if let stamp {
                for mid in movedIDs where pendingByID[mid] != nil {
                    pendingByID[mid]?.verifiedCopy = stamp
                    records.append(JournalRecord(op: "v", id: mid.uuidString, val: stamp))
                }
            }
            pendingByID.removeValue(forKey: c.id)
            if let target = c.movedTo {
                movedByTarget[target]?.removeAll { $0 == c.id }
                if movedByTarget[target]?.isEmpty == true { movedByTarget.removeValue(forKey: target) }
            }
            partial.removeValue(forKey: c.id.uuidString)
            if pendingByID.isEmpty {
                pendingOrder = []
                pendingHead = 0
                movedByTarget = [:]
                try saveSnapshotLocked()
            } else {
                records.append(JournalRecord(op: "f", id: c.id.uuidString, val: nil))
                try appendJournalLocked(records)
            }
        }
        try? fm.removeItem(at: dir.appendingPathComponent(c.id.uuidString))
        label(c, "Done")
    }

    func nextBatchLocked() -> [Change] {
        while pendingHead < pendingOrder.count, pendingByID[pendingOrder[pendingHead]] == nil {
            pendingHead += 1
        }
        guard pendingHead < pendingOrder.count,
              let first = pendingByID[pendingOrder[pendingHead]]
        else {
            accepting = false
            return []
        }
        var group = [Change]()
        var idx = pendingHead
        while idx < pendingOrder.count {
            let id = pendingOrder[idx]
            idx += 1
            guard let c = pendingByID[id] else { continue }
            if c.batch != first.batch { break }
            group.append(c)
        }
        return group
    }
}
