import CryptoKit
import Foundation
import Observation

struct Checkpoint: Codable {
    var pending: [Change]
    var partial = [String: String]()
}

private struct JournalRecord: Codable {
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
    @ObservationIgnored private let lock = NSLock()
    @ObservationIgnored private var pendingOrder = [UUID]()
    @ObservationIgnored private var pendingHead = 0
    @ObservationIgnored private var pendingByID = [UUID: Change]()
    @ObservationIgnored private var movedByTarget = [Place: [UUID]]()
    @ObservationIgnored private var partial = [String: String]()
    @ObservationIgnored private var snapshotHash = ""
    @ObservationIgnored private var journalHandle: FileHandle?
    @ObservationIgnored private var stop: Halt?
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

    private func appendJournalLocked(_ records: [JournalRecord]) throws {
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

    private func check() throws { if let halt = lock.withLock({ stop }) { throw halt } }

    // Coalesce rapid small-file label bursts (~30 Hz max) while keeping idle updates immediate.
    private func label(_ c: Change, _ text: String) {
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
    @discardableResult private func phase(_ c: Change, _ name: String, offset: Int? = nil) -> (Int) -> Void {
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

    private let s3SmallBatchMaxBytes = 2 * 1024 * 1024
    private let s3SmallBatchChunkSize = 64

    private func finish(_ c: Change, knownStamp: String? = nil) throws {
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

    private func nextBatchLocked() -> [Change] {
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

    private func verifyMoveCopy(_ c: Change) throws {
        if let copy = c.movedTo {
            guard let stamp = lock.withLock({ pendingByID[c.id]?.verifiedCopy }),
                  try copy.fingerprint() == stamp
            else { throw Problem("Moved copy changed or is missing. Kept the original.") }
        }
    }

    private func executeS3DeleteBatch(_ items: [Change], errors: Failures) throws {
        guard let anchor = items.first?.target else { return }
        try check()

        // Step 1: verify move copies and filter out any stale/modified targets BEFORE batch delete.
        let byParent = Dictionary(grouping: items, by: { $0.target.parent })
        let parentOrder = byParent.keys.sorted { $0.path < $1.path }
        let verifiedLock = NSLock()
        var verifiedByID = [UUID: Change]()

        let bulkParents = parentOrder.filter { (byParent[$0]?.count ?? 0) >= 4 }
        let smallItems = parentOrder.filter { (byParent[$0]?.count ?? 0) < 4 }.flatMap { byParent[$0] ?? [] }

        if !bulkParents.isEmpty {
            let workers = min(4, bulkParents.count)
            let cursorLock = NSLock()
            var nextParent = 0
            DispatchQueue.concurrentPerform(iterations: workers) { _ in
                while true {
                    if self.lock.withLock({ self.stop != nil }) { return }
                    let idx: Int? = cursorLock.withLock {
                        guard nextParent < bulkParents.count else { return nil }
                        let i = nextParent
                        nextParent += 1
                        return i
                    }
                    guard let i = idx else { return }
                    let parent = bulkParents[i]
                    let children = byParent[parent] ?? []
                    do {
                        try self.check()
                        let listed = try parent.list(sorted: false)
                        var byName = [String: Item](minimumCapacity: listed.count)
                        for entry in listed { byName[entry.name] = entry }
                        for c in children {
                            do {
                                try self.check()
                                try self.verifyMoveCopy(c)
                                if let expected = c.before {
                                    guard let item = byName[c.target.leaf],
                                          !item.folder, !item.link,
                                          item.versionToken == expected
                                    else { throw Problem("Destination changed. Preview again: " + c.target.address) }
                                } else {
                                    try c.target.check(nil)
                                }
                                verifiedLock.withLock { verifiedByID[c.id] = c }
                            } catch {
                                self.label(c, error is Halt ? "Paused" : "Failed")
                                errors.record(error)
                                if error is Halt { return }
                            }
                        }
                    } catch {
                        for c in children {
                            self.label(c, error is Halt ? "Paused" : "Failed")
                        }
                        errors.record(error)
                        if error is Halt { return }
                    }
                }
            }
            try check()
        }

        if !smallItems.isEmpty {
            let workers = min(4, smallItems.count)
            let cursorLock = NSLock()
            var nextItem = 0
            DispatchQueue.concurrentPerform(iterations: workers) { _ in
                while true {
                    if self.lock.withLock({ self.stop != nil }) { return }
                    let idx: Int? = cursorLock.withLock {
                        guard nextItem < smallItems.count else { return nil }
                        let i = nextItem
                        nextItem += 1
                        return i
                    }
                    guard let i = idx else { return }
                    let c = smallItems[i]
                    do {
                        try self.check()
                        try self.verifyMoveCopy(c)
                        try c.target.check(c.before)
                        verifiedLock.withLock { verifiedByID[c.id] = c }
                    } catch {
                        self.label(c, error is Halt ? "Paused" : "Failed")
                        errors.record(error)
                        if error is Halt { return }
                    }
                }
            }
            try check()
        }

        let verified = items.filter { verifiedByID[$0.id] != nil }
        guard !verified.isEmpty else { return }

        // Step 2: delete only verified objects in <=1,000-key batches.
        var cursor = 0
        while cursor < verified.count {
            try check()
            let start = cursor
            var argBytes = 32
            while cursor < verified.count && (cursor - start) < 1000 {
                let itemBytes = verified[cursor].target.address.utf8.count + 2
                if cursor > start && argBytes + itemBytes > 200_000 { break }
                argBytes += itemBytes
                cursor += 1
            }
            let chunk = Array(verified[start ..< cursor])
            if chunk.count == 1 {
                let c = chunk[0]
                do {
                    try runMonitored { try c.target.run(["remove-file", c.target.address], register: $0) }
                    try check()
                    try finish(c)
                } catch {
                    if let halt = lock.withLock({ stop }) { throw halt }
                    label(c, "Failed")
                    errors.record(error)
                }
                continue
            }
            do {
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
                throw halt
            } catch {
                if let halt = lock.withLock({ stop }) { throw halt }
                for c in chunk { label(c, "Failed") }
                errors.record(error)
                break
            }
        }
    }

    private func executeSftpDeleteBatch(_ items: [Change], errors: Failures) throws {
        guard let anchor = items.first?.target else { return }
        try check()

        // Step 1: check move copies first so unverified move sources are never touched.
        var candidates = [Change]()
        candidates.reserveCapacity(items.count)
        for c in items {
            try check()
            do {
                try verifyMoveCopy(c)
                candidates.append(c)
            } catch {
                label(c, "Failed")
                errors.record(error)
            }
        }
        guard !candidates.isEmpty else { return }

        // Step 2: batch-verify `before` tokens via O(k) SFTP `version-of` over the warm ControlMaster.
        var verified = [Change]()
        verified.reserveCapacity(candidates.count)
        var vCursor = 0
        while vCursor < candidates.count {
            try check()
            let start = vCursor
            var argBytes = 32
            while vCursor < candidates.count && (vCursor - start) < 200 {
                let itemBytes = candidates[vCursor].target.address.utf8.count + 2
                if vCursor > start && argBytes + itemBytes > 128_000 { break }
                argBytes += itemBytes
                vCursor += 1
            }
            let slice = Array(candidates[start ..< vCursor])
            let withExpected = slice.filter { $0.before != nil }
            let withoutExpected = slice.filter { $0.before == nil }

            for c in withoutExpected {
                do {
                    try check()
                    try c.target.check(nil)
                    verified.append(c)
                } catch {
                    if let halt = lock.withLock({ stop }) { throw halt }
                    label(c, "Failed")
                    errors.record(error)
                }
            }

            if withExpected.count == 1 {
                let c = withExpected[0]
                do {
                    try check()
                    try c.target.check(c.before)
                    verified.append(c)
                } catch {
                    if let halt = lock.withLock({ stop }) { throw halt }
                    label(c, "Failed")
                    errors.record(error)
                }
            } else if withExpected.count >= 2 {
                do {
                    var versions = [BatchVersion]()
                    try runMonitored { track in
                        versions = try anchor.versionsBatch(withExpected.map(\.target), register: track)
                    }
                    if let halt = lock.withLock({ stop }) { throw halt }
                    for (idx, c) in withExpected.enumerated() {
                        let v = versions[idx]
                        if v.ok, let expected = c.before, v.etag == expected,
                           (c.size <= 0 || v.size == c.size)
                        {
                            verified.append(c)
                        } else {
                            label(c, "Failed")
                            errors.record(Problem("Destination changed. Preview again: " + c.target.address))
                        }
                    }
                } catch let halt as Halt {
                    throw halt
                } catch {
                    if let halt = lock.withLock({ stop }) { throw halt }
                    for c in withExpected { label(c, "Failed") }
                    errors.record(error)
                    break
                }
            }
        }
        guard !verified.isEmpty else { return }

        // Step 3: batch-remove verified SFTP files and attribute any partial failures accurately.
        var dCursor = 0
        while dCursor < verified.count {
            try check()
            let start = dCursor
            var argBytes = 32
            while dCursor < verified.count && (dCursor - start) < 200 {
                let itemBytes = verified[dCursor].target.address.utf8.count + 2
                if dCursor > start && argBytes + itemBytes > 128_000 { break }
                argBytes += itemBytes
                dCursor += 1
            }
            let chunk = Array(verified[start ..< dCursor])
            if chunk.count == 1 {
                let c = chunk[0]
                do {
                    try runMonitored { try c.target.run(["remove-file", c.target.address], register: $0) }
                    try check()
                    try finish(c)
                } catch {
                    if let halt = lock.withLock({ stop }) { throw halt }
                    label(c, "Failed")
                    errors.record(error)
                }
                continue
            }
            do {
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
                throw halt
            } catch {
                if let halt = lock.withLock({ stop }) { throw halt }
                for c in chunk { label(c, "Failed") }
                errors.record(error)
                break
            }
        }
    }

    func isEligibleSftpUpload(_ c: Change) -> Bool {
        guard (c.step == .copy || c.step == .replace), !c.direct, !c.relay, let a = c.source else { return false }
        guard a.local, c.target.sftp, !c.target.hasSftpGlob, c.target.address.utf8.count <= 1900 else { return false }
        guard c.size >= 0, c.size <= sftpBatchMaxFileSize else { return false }
        guard ProcessInfo.processInfo.environment["TF_SFTP_LEGACY"] != "1" else { return false }
        return lock.withLock { partial[c.id.uuidString] == nil }
    }

    func isEligibleSftpDownload(_ c: Change) -> Bool {
        guard (c.step == .copy || c.step == .replace), !c.direct, !c.relay, let a = c.source else { return false }
        guard a.sftp, c.target.local, !a.hasSftpGlob, a.address.utf8.count <= 1900 else { return false }
        guard c.size >= 0, c.size <= sftpBatchMaxFileSize else { return false }
        guard ProcessInfo.processInfo.environment["TF_SFTP_LEGACY"] != "1" else { return false }
        let hasSavedPartial = lock.withLock { partial[c.id.uuidString] != nil }
            || fm.fileExists(atPath: dir.appendingPathComponent(c.id.uuidString).appendingPathComponent("partial").path)
        return !hasSavedPartial
    }

    private func verifyRemoteDestinations(
        _ items: [Change],
        anchor: Place,
        errors: Failures
    ) throws -> [Change] {
        guard !items.isEmpty else { return [] }
        if items.count == 1 {
            let c = items[0]
            phase(c, "Checking destination")
            do {
                try check()
                try c.target.check(c.before)
                return [c]
            } catch let halt as Halt {
                throw halt
            } catch {
                if let halt = lock.withLock({ stop }) { throw halt }
                label(c, "Failed")
                errors.record(error)
                return []
            }
        }
        for c in items { phase(c, "Checking destination") }
        var versions = [BatchVersion]()
        try runMonitored { track in
            versions = try anchor.versionsBatch(items.map(\.target), register: track)
        }
        if let halt = lock.withLock({ stop }) { throw halt }
        var eligible = [Change]()
        eligible.reserveCapacity(items.count)
        for (idx, c) in items.enumerated() {
            let v = versions[idx]
            if let expected = c.before {
                if v.ok && v.etag == expected {
                    eligible.append(c)
                } else {
                    label(c, "Failed")
                    errors.record(Problem("Destination changed. Preview again: " + c.target.address))
                }
            } else {
                if !v.ok && Place.isRemoteNotFoundError(v.error) {
                    eligible.append(c)
                } else if v.ok || Place.isRemoteConflictError(v.error) {
                    label(c, "Failed")
                    errors.record(Problem("Destination changed. Preview again: " + c.target.address))
                } else {
                    label(c, "Failed")
                    errors.record(Problem(v.error.isEmpty ? "Destination changed. Preview again: " + c.target.address : v.error))
                }
            }
        }
        return eligible
    }

    private func verifyRemoteSources(
        _ items: [Change],
        anchor: Place,
        phaseName: String,
        mismatchMessage: (Place) -> String,
        errors: Failures
    ) throws -> [Change] {
        guard !items.isEmpty else { return [] }
        let withOriginal = items.filter { $0.original != nil }
        if withOriginal.isEmpty { return items }
        var passedIDs = Set<UUID>()
        for c in items where c.original == nil { passedIDs.insert(c.id) }

        if withOriginal.count == 1 {
            let c = withOriginal[0]
            guard let a = c.source, let original = c.original else { return [] }
            phase(c, phaseName)
            do {
                try check()
                if try a.matches(original, size: c.size) {
                    passedIDs.insert(c.id)
                } else {
                    label(c, "Failed")
                    errors.record(Problem(mismatchMessage(a)))
                }
            } catch let halt as Halt {
                throw halt
            } catch {
                if let halt = lock.withLock({ stop }) { throw halt }
                label(c, "Failed")
                errors.record(error)
            }
        } else {
            for c in withOriginal { phase(c, phaseName) }
            var versions = [BatchVersion]()
            try runMonitored { track in
                versions = try anchor.versionsBatch(withOriginal.map { $0.source! }, register: track)
            }
            if let halt = lock.withLock({ stop }) { throw halt }
            for (idx, c) in withOriginal.enumerated() {
                let v = versions[idx]
                if v.ok, let expected = c.original, v.etag == expected,
                   (c.size <= 0 || v.size == c.size)
                {
                    passedIDs.insert(c.id)
                } else {
                    label(c, "Failed")
                    errors.record(Problem(mismatchMessage(c.source!)))
                }
            }
        }
        return items.filter { passedIDs.contains($0.id) }
    }

    private func executeSftpUploadBatch(_ items: [Change], errors: Failures) throws {
        guard let anchor = items.first?.target else { return }
        var cursor = 0
        while cursor < items.count {
            try check()
            let start = cursor
            var argBytes = 32
            var seenTargets = Set<String>()
            while cursor < items.count && (cursor - start) < sftpTransferBatchSize {
                let c = items[cursor]
                let itemBytes = c.target.address.utf8.count + 2
                if cursor > start && (argBytes + itemBytes > 128_000 || seenTargets.contains(c.target.path)) { break }
                seenTargets.insert(c.target.path)
                argBytes += itemBytes
                cursor += 1
            }
            let chunk = Array(items[start ..< cursor])

            // Step 1: verify local sources in O(1) without network calls.
            var sourceChecked = [Change]()
            sourceChecked.reserveCapacity(chunk.count)
            for c in chunk {
                try check()
                guard let a = c.source else {
                    label(c, "Failed")
                    errors.record(Problem("Missing source"))
                    continue
                }
                phase(c, "Checking source")
                if let original = c.original {
                    do {
                        guard try a.matches(original, size: c.size) else {
                            throw Problem("Source changed. Refresh and preview again: " + a.address)
                        }
                    } catch {
                        label(c, "Failed")
                        errors.record(error)
                        continue
                    }
                }
                sourceChecked.append(c)
            }
            guard !sourceChecked.isEmpty else { continue }

            // Step 2: ONE pipelined batch-version on all remote targets to verify c.before.
            let eligible: [Change]
            do {
                eligible = try verifyRemoteDestinations(sourceChecked, anchor: anchor, errors: errors)
            } catch let halt as Halt {
                throw halt
            } catch {
                if let halt = lock.withLock({ stop }) { throw halt }
                for c in sourceChecked { label(c, "Failed") }
                errors.record(error)
                break
            }
            guard !eligible.isEmpty else { continue }

            // Step 3: upload eligible files in ONE pipelined sftp-batch put call.
            try check()
            if eligible.count == 1 {
                let c = eligible[0]
                do {
                    try write(c, from: c.source!.url, name: "Uploading")
                    try check()
                    try finish(c)
                } catch let halt as Halt {
                    throw halt
                } catch {
                    if let halt = lock.withLock({ stop }) { throw halt }
                    label(c, "Failed")
                    errors.record(error)
                }
                continue
            }

            for c in eligible { phase(c, "Uploading") }
            let ops: [[String: Any]] = eligible.map {
                ["op": "put", "local": $0.source!.path, "remote": $0.target.address]
            }
            let results: [String]
            do {
                var out = [String]()
                try runMonitored { track in
                    out = try anchor.runSftpBatch(ops, register: track)
                }
                results = out
            } catch let halt as Halt {
                throw halt
            } catch {
                if let halt = lock.withLock({ stop }) { throw halt }
                for c in eligible { label(c, "Failed") }
                errors.record(error)
                break
            }
            if let halt = lock.withLock({ stop }) { throw halt }

            var succeeded = [Change]()
            succeeded.reserveCapacity(eligible.count)
            for (idx, c) in eligible.enumerated() {
                let msg = results[idx]
                if msg.isEmpty {
                    succeeded.append(c)
                } else {
                    label(c, "Failed")
                    errors.record(Problem(msg))
                }
            }
            guard !succeeded.isEmpty else { continue }

            // Batch remote fingerprint verification for any succeeded files paired with move deletions.
            let needMoveStamp = succeeded.filter { c in
                lock.withLock { !(movedByTarget[c.target]?.isEmpty ?? true) }
            }
            var moveStamps = [UUID: String]()
            var moveFailed = Set<UUID>()
            if needMoveStamp.count >= 2 {
                do {
                    var versions = [BatchVersion]()
                    try runMonitored { track in
                        versions = try anchor.versionsBatch(needMoveStamp.map(\.target), register: track)
                    }
                    if let halt = lock.withLock({ stop }) { throw halt }
                    for (idx, c) in needMoveStamp.enumerated() {
                        let v = versions[idx]
                        if v.ok {
                            moveStamps[c.id] = v.etag
                        } else {
                            moveFailed.insert(c.id)
                            label(c, "Failed")
                            errors.record(Problem(v.error.isEmpty ? "Could not verify uploaded file: " + c.target.address : v.error))
                        }
                    }
                } catch let halt as Halt {
                    throw halt
                } catch {
                    if let halt = lock.withLock({ stop }) { throw halt }
                    for c in needMoveStamp {
                        moveFailed.insert(c.id)
                        label(c, "Failed")
                    }
                    errors.record(error)
                }
            }

            for c in succeeded where !moveFailed.contains(c.id) {
                try finish(c, knownStamp: moveStamps[c.id])
            }
        }
    }

    private func executeSftpDownloadBatch(_ items: [Change], errors: Failures) throws {
        guard let anchor = items.first?.source else { return }
        var cursor = 0
        while cursor < items.count {
            try check()
            let start = cursor
            var argBytes = 32
            var seenTargets = Set<String>()
            while cursor < items.count && (cursor - start) < sftpTransferBatchSize {
                let c = items[cursor]
                let itemBytes = (c.source?.address.utf8.count ?? 0) + 2
                let lowerTarget = c.target.path.lowercased()
                if cursor > start && (argBytes + itemBytes > 128_000 || seenTargets.contains(lowerTarget)) { break }
                seenTargets.insert(lowerTarget)
                argBytes += itemBytes
                cursor += 1
            }
            let chunk = Array(items[start ..< cursor])

            // Step 1: verify local destinations in O(1) without network calls.
            var destChecked = [Change]()
            destChecked.reserveCapacity(chunk.count)
            for c in chunk {
                try check()
                phase(c, "Checking destination")
                do {
                    try c.target.check(c.before)
                    destChecked.append(c)
                } catch {
                    label(c, "Failed")
                    errors.record(error)
                }
            }
            guard !destChecked.isEmpty else { continue }

            // Step 2: ONE pipelined batch-version on all remote sources to verify c.original.
            let eligible: [Change]
            do {
                eligible = try verifyRemoteSources(
                    destChecked,
                    anchor: anchor,
                    phaseName: "Checking source",
                    mismatchMessage: { "Source changed. Refresh and preview again: " + $0.address },
                    errors: errors
                )
            } catch let halt as Halt {
                throw halt
            } catch {
                if let halt = lock.withLock({ stop }) { throw halt }
                for c in destChecked { label(c, "Failed") }
                errors.record(error)
                break
            }
            guard !eligible.isEmpty else { continue }

            // Step 3: stage downloads into temp files (in dest folder if cross-volume, else queue dir).
            var staged = [(change: Change, stageFile: URL, cleanupDir: URL?)]()
            staged.reserveCapacity(eligible.count)
            defer {
                for entry in staged {
                    try? fm.removeItem(at: entry.stageFile)
                    if let d = entry.cleanupDir { try? fm.removeItem(at: d) }
                }
            }
            for c in eligible {
                try check()
                let id = c.id.uuidString
                let stageFile: URL
                let cleanupDir: URL?
                do {
                    if !sameVolume(dir, c.target.parent.url) {
                        stageFile = c.target.parent.url.appendingPathComponent(".transfusion-\(id).part")
                        cleanupDir = nil
                    } else {
                        let tmp = dir.appendingPathComponent(id)
                        try privateFolder(tmp)
                        stageFile = tmp.appendingPathComponent("partial")
                        cleanupDir = tmp
                    }
                    try? fm.removeItem(at: stageFile)
                    staged.append((c, stageFile, cleanupDir))
                } catch {
                    label(c, "Failed")
                    errors.record(error)
                }
            }
            guard !staged.isEmpty else { continue }

            // Step 4: download all staged files in ONE pipelined sftp-batch get call.
            try check()
            var downloaded = [(change: Change, stageFile: URL, cleanupDir: URL?)]()
            downloaded.reserveCapacity(staged.count)
            if staged.count == 1 {
                let entry = staged[0]
                let c = entry.change
                phase(c, "Downloading")
                do {
                    try runMonitored { try c.source!.read(to: entry.stageFile, register: $0) }
                    if let halt = lock.withLock({ stop }) { throw halt }
                    if c.size > 0 {
                        var st = stat()
                        guard Darwin.lstat(entry.stageFile.path, &st) == 0, Int(st.st_size) == c.size else {
                            throw Problem("Source changed during copy")
                        }
                    }
                    downloaded.append(entry)
                } catch let halt as Halt {
                    throw halt
                } catch {
                    if let halt = lock.withLock({ stop }) { throw halt }
                    label(c, "Failed")
                    errors.record(error)
                }
            } else {
                for entry in staged { phase(entry.change, "Downloading") }
                let ops: [[String: Any]] = staged.map {
                    ["op": "get", "remote": $0.change.source!.address, "local": $0.stageFile.path]
                }
                let results: [String]
                do {
                    var out = [String]()
                    try runMonitored { track in
                        out = try anchor.runSftpBatch(ops, register: track)
                    }
                    results = out
                } catch let halt as Halt {
                    throw halt
                } catch {
                    if let halt = lock.withLock({ stop }) { throw halt }
                    for entry in staged { label(entry.change, "Failed") }
                    errors.record(error)
                    break
                }
                if let halt = lock.withLock({ stop }) { throw halt }

                for (idx, entry) in staged.enumerated() {
                    let c = entry.change
                    let msg = results[idx]
                    if !msg.isEmpty {
                        label(c, "Failed")
                        errors.record(Problem(msg))
                        continue
                    }
                    if c.size > 0 {
                        var st = stat()
                        guard Darwin.lstat(entry.stageFile.path, &st) == 0, Int(st.st_size) == c.size else {
                            label(c, "Failed")
                            errors.record(Problem("Source changed during copy"))
                            continue
                        }
                    }
                    downloaded.append(entry)
                }
            }
            guard !downloaded.isEmpty else { continue }

            // Step 5: ONE pipelined post-batch batch-version check so mid-transfer source edits are never committed.
            let verifiedChanges: [Change]
            do {
                verifiedChanges = try verifyRemoteSources(
                    downloaded.map(\.change),
                    anchor: anchor,
                    phaseName: "Verifying",
                    mismatchMessage: { _ in "Source changed during copy" },
                    errors: errors
                )
            } catch let halt as Halt {
                throw halt
            } catch {
                if let halt = lock.withLock({ stop }) { throw halt }
                for entry in downloaded { label(entry.change, "Failed") }
                errors.record(error)
                break
            }
            let verifiedIDs = Set(verifiedChanges.map(\.id))

            // Step 6: re-check local destination, atomically move staged files into place, and commit WAL finish.
            for entry in downloaded where verifiedIDs.contains(entry.change.id) {
                try check()
                let c = entry.change
                do {
                    phase(c, "Checking destination")
                    try c.target.check(c.before)
                    phase(c, "Saving")
                    try c.target.write(from: entry.stageFile)
                    try finish(c)
                } catch let halt as Halt {
                    throw halt
                } catch {
                    if let halt = lock.withLock({ stop }) { throw halt }
                    label(c, "Failed")
                    errors.record(error)
                }
            }
        }
    }

    private func executeSftpDirOpBatch(_ items: [Change], op: String, errors: Failures) throws {
        guard let anchor = items.first?.target else { return }
        var cursor = 0
        while cursor < items.count {
            try check()
            let start = cursor
            var argBytes = 32
            while cursor < items.count && (cursor - start) < 200 {
                let itemBytes = items[cursor].target.address.utf8.count + 2
                if cursor > start && argBytes + itemBytes > 128_000 { break }
                argBytes += itemBytes
                cursor += 1
            }
            let chunk = Array(items[start ..< cursor])
            let ops: [[String: Any]] = chunk.map { ["op": op, "remote": $0.target.address] }
            let results: [String]
            do {
                var out = [String]()
                try runMonitored { track in
                    out = try anchor.runSftpBatch(ops, register: track)
                }
                results = out
            } catch let halt as Halt {
                throw halt
            } catch {
                if let halt = lock.withLock({ stop }) { throw halt }
                for c in chunk { label(c, "Failed") }
                errors.record(error)
                break
            }
            if let halt = lock.withLock({ stop }) { throw halt }
            for (idx, c) in chunk.enumerated() {
                if results[idx].isEmpty {
                    try finish(c)
                } else {
                    label(c, "Failed")
                    errors.record(Problem(results[idx]))
                }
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

    private func executeS3UploadBatch(_ items: [Change], errors: Failures) throws {
        guard let anchor = items.first?.target else { return }
        var cursor = 0
        while cursor < items.count {
            try check()
            let end = min(cursor + s3SmallBatchChunkSize, items.count)
            let slice = Array(items[cursor ..< end])
            cursor = end

            // Step 1: O(1) local source checks (regular non-symlink file, <= 2 MB, unchanged).
            var candidates = [Change]()
            candidates.reserveCapacity(slice.count)
            for c in slice {
                try check()
                guard let src = c.source else {
                    label(c, "Failed")
                    errors.record(Problem("Missing source"))
                    continue
                }
                phase(c, "Checking source")
                do {
                    var st = stat()
                    guard Darwin.lstat(src.path, &st) == 0,
                          (st.st_mode & S_IFMT) == S_IFREG
                    else { throw Problem("Expected a regular file: " + src.path) }
                    if Int(st.st_size) > s3SmallBatchMaxBytes {
                        // File grew past small-file threshold; run through standard single-file path.
                        try transfer(c)
                        try finish(c)
                        continue
                    }
                    if let original = c.original {
                        guard try src.matches(original, size: c.size)
                        else { throw Problem("Source changed. Refresh and preview again: " + src.address) }
                    }
                    candidates.append(c)
                } catch let halt as Halt {
                    throw halt
                } catch {
                    label(c, "Failed")
                    errors.record(error)
                }
            }
            guard !candidates.isEmpty else { continue }

            // Step 2: ONE pooled `version-batch` call to check all remote destinations.
            var verified = [Change]()
            verified.reserveCapacity(candidates.count)
            if candidates.count == 1 {
                let c = candidates[0]
                phase(c, "Checking destination")
                do {
                    try c.target.check(c.before)
                    verified.append(c)
                } catch let halt as Halt {
                    throw halt
                } catch {
                    if let halt = lock.withLock({ stop }) { throw halt }
                    label(c, "Failed")
                    errors.record(error)
                }
            } else {
                for c in candidates { phase(c, "Checking destination") }
                do {
                    var versions = [BatchVersion]()
                    try runMonitored { track in
                        versions = try anchor.versionsBatch(candidates.map(\.target), register: track)
                    }
                    if let halt = lock.withLock({ stop }) { throw halt }
                    for (idx, c) in candidates.enumerated() {
                        let v = versions[idx]
                        if let expected = c.before {
                            if v.ok && v.etag == expected {
                                verified.append(c)
                            } else {
                                label(c, "Failed")
                                errors.record(Problem("Destination changed. Preview again: " + c.target.address))
                            }
                        } else {
                            if v.ok || Place.isRemoteConflictError(v.error) {
                                label(c, "Failed")
                                errors.record(Problem("Destination changed. Preview again: " + c.target.address))
                            } else if Place.isRemoteNotFoundError(v.error) {
                                verified.append(c)
                            } else {
                                label(c, "Failed")
                                errors.record(Problem(v.error.isEmpty ? "Destination check failed." : v.error))
                            }
                        }
                    }
                } catch let halt as Halt {
                    throw halt
                } catch {
                    if let halt = lock.withLock({ stop }) { throw halt }
                    for c in candidates { label(c, "Failed") }
                    errors.record(error)
                    continue
                }
            }
            guard !verified.isEmpty else { continue }

            // Step 3: ONE pooled `put-batch` over warm Keep-Alive connections.
            try check()
            for c in verified { phase(c, "Uploading") }
            let ops: [[String: Any]] = verified.map { c in
                ["op": "put", "remote": c.target.address, "local": c.source!.path]
            }
            do {
                var results = [S3BatchItemResult]()
                try runMonitored { track in
                    results = try anchor.runS3Batch(ops, register: track)
                }
                if let halt = lock.withLock({ stop }) { throw halt }
                for (idx, c) in verified.enumerated() {
                    let res = results[idx]
                    if res.ok {
                        try finish(c, knownStamp: res.etag.isEmpty ? nil : res.etag)
                    } else {
                        label(c, "Failed")
                        errors.record(Problem(res.error.isEmpty ? "S3 upload failed." : res.error))
                    }
                }
            } catch let halt as Halt {
                throw halt
            } catch {
                if let halt = lock.withLock({ stop }) { throw halt }
                for c in verified { label(c, "Failed") }
                errors.record(error)
            }
        }
    }

    private func executeS3DownloadBatch(_ items: [Change], errors: Failures) throws {
        guard let anchor = items.first?.source else { return }
        var cursor = 0
        while cursor < items.count {
            try check()
            let end = min(cursor + s3SmallBatchChunkSize, items.count)
            let slice = Array(items[cursor ..< end])
            cursor = end

            // Step 1: O(1) local destination checks (symlink, case collision, stale destination).
            var localOK = [Change]()
            localOK.reserveCapacity(slice.count)
            for c in slice {
                try check()
                phase(c, "Checking destination")
                do {
                    try c.target.check(c.before)
                    localOK.append(c)
                } catch let halt as Halt {
                    throw halt
                } catch {
                    label(c, "Failed")
                    errors.record(error)
                }
            }
            guard !localOK.isEmpty else { continue }

            // Step 2: ONE pooled `version-batch` call to verify all remote sources with `original`.
            var verified = [Change]()
            verified.reserveCapacity(localOK.count)
            let withOriginal = localOK.filter { $0.original != nil }
            let withoutOriginal = localOK.filter { $0.original == nil }
            verified.append(contentsOf: withoutOriginal)

            if withOriginal.count == 1 {
                let c = withOriginal[0]
                phase(c, "Checking source")
                do {
                    if let original = c.original, let src = c.source {
                        guard try src.matches(original, size: c.size)
                        else { throw Problem("Source changed. Refresh and preview again: " + src.address) }
                    }
                    verified.append(c)
                } catch let halt as Halt {
                    throw halt
                } catch {
                    if let halt = lock.withLock({ stop }) { throw halt }
                    label(c, "Failed")
                    errors.record(error)
                }
            } else if withOriginal.count >= 2 {
                for c in withOriginal { phase(c, "Checking source") }
                do {
                    var versions = [BatchVersion]()
                    try runMonitored { track in
                        versions = try anchor.versionsBatch(withOriginal.map { $0.source! }, register: track)
                    }
                    if let halt = lock.withLock({ stop }) { throw halt }
                    for (idx, c) in withOriginal.enumerated() {
                        let v = versions[idx]
                        if v.ok, let original = c.original, v.etag == original,
                           (c.size <= 0 || v.size == c.size)
                        {
                            verified.append(c)
                        } else {
                            label(c, "Failed")
                            errors.record(Problem("Source changed. Refresh and preview again: " + c.source!.address))
                        }
                    }
                } catch let halt as Halt {
                    throw halt
                } catch {
                    if let halt = lock.withLock({ stop }) { throw halt }
                    for c in withOriginal { label(c, "Failed") }
                    errors.record(error)
                }
            }
            guard !verified.isEmpty else { continue }

            // Step 3: Stage paths and run ONE pooled `get-batch` returning ETag from GET headers
            // (eliminating all redundant post-GET HEAD calls).
            try check()
            let batchStageRoot = dir.appendingPathComponent("s3-batch-" + UUID().uuidString)
            try privateFolder(batchStageRoot)
            var stageFiles = [URL]()
            stageFiles.reserveCapacity(verified.count)
            defer {
                for sf in stageFiles { try? fm.removeItem(at: sf) }
                try? fm.removeItem(at: batchStageRoot)
            }
            for (idx, c) in verified.enumerated() {
                let b = c.target
                let sf: URL
                if !sameVolume(dir, b.parent.url) {
                    sf = b.parent.url.appendingPathComponent(".transfusion-\(c.id.uuidString).part")
                } else {
                    sf = batchStageRoot.appendingPathComponent("\(idx).part")
                }
                try? fm.removeItem(at: sf)
                stageFiles.append(sf)
                phase(c, "Downloading")
            }

            let ops: [[String: Any]] = verified.enumerated().map { idx, c in
                ["op": "get", "remote": c.source!.address, "local": stageFiles[idx].path]
            }
            do {
                var results = [S3BatchItemResult]()
                try runMonitored { track in
                    results = try anchor.runS3Batch(ops, register: track)
                }
                if let halt = lock.withLock({ stop }) { throw halt }
                for (idx, c) in verified.enumerated() {
                    let res = results[idx]
                    let sf = stageFiles[idx]
                    if !res.ok {
                        try? fm.removeItem(at: sf)
                        label(c, "Failed")
                        errors.record(Problem(res.error.isEmpty ? "S3 download failed." : res.error))
                        continue
                    }
                    do {
                        try check()
                        if c.size > 0 {
                            var st = stat()
                            guard Darwin.lstat(sf.path, &st) == 0, Int(st.st_size) == c.size else {
                                throw Problem("Source changed during copy")
                            }
                        }
                        if let original = c.original {
                            if !res.etag.isEmpty {
                                guard res.etag == original else {
                                    throw Problem("Source changed during copy")
                                }
                            } else if let src = c.source {
                                guard try src.matches(original, size: c.size) else {
                                    throw Problem("Source changed during copy")
                                }
                            }
                        }
                        try c.target.check(c.before)
                        try c.target.write(from: sf)
                        try finish(c)
                    } catch let halt as Halt {
                        try? fm.removeItem(at: sf)
                        throw halt
                    } catch {
                        try? fm.removeItem(at: sf)
                        label(c, "Failed")
                        errors.record(error)
                    }
                }
            } catch let halt as Halt {
                throw halt
            } catch {
                if let halt = lock.withLock({ stop }) { throw halt }
                for c in verified { label(c, "Failed") }
                errors.record(error)
            }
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
    private func write(_ c: Change, from file: URL, name: String) throws {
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

private final class Failures: @unchecked Sendable {
    private let lock = NSLock()
    var first: Error?
    var hasError: Bool { lock.withLock { first != nil } }
    func record(_ e: Error) { lock.withLock { if first == nil { first = e } } }
}
