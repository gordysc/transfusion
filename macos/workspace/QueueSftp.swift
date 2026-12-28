import Foundation

/// Runs many small SFTP changes with one `transfusion` call.
extension QueueModel {
    func executeSftpDeleteBatch(_ items: [Change], errors: Failures) throws {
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

    func executeSftpUploadBatch(_ items: [Change], errors: Failures) throws {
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

    func executeSftpDownloadBatch(_ items: [Change], errors: Failures) throws {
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

    func executeSftpDirOpBatch(_ items: [Change], op: String, errors: Failures) throws {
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
}
