import Foundation

/// Runs many small S3 changes with one `transfusion` call.
extension QueueModel {
    func executeS3DeleteBatch(_ items: [Change], errors: Failures) throws {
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

    func executeS3UploadBatch(_ items: [Change], errors: Failures) throws {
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

    func executeS3DownloadBatch(_ items: [Change], errors: Failures) throws {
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
}
