import Foundation

/// Starts the workspace checks: `make test/workspace` builds and runs them.
///
/// `@main` marks where the program starts. The app has its own `@main` in `App.swift`, and a program can
/// have only one, so the test build leaves that file out. The other app files are compiled in, which lets
/// the checks call them directly.
@main
struct WorkspaceTest {
    /// Runs every check, then ends the process with code 0 on success or 1 on failure.
    ///
    /// `@MainActor` keeps the checks on the main thread, where the app itself uses these types.
    /// A failed `precondition` stops the process at once, so only thrown errors reach `catch`.
    @MainActor static func main() {
        do {
            try smokeTest()
            print("Workspace checks passed")
            exit(0)
        } catch {
            // Inside `catch`, Swift provides the thrown value as `error`.
            FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }
}

func smokeTest() throws {
    let tab = Pair()
    precondition(tab.left.place.local && !tab.left.disconnected)
    precondition(tab.right.disconnected && tab.right.address.isEmpty)
    tab.right.address = tab.left.address
    tab.right.go()
    precondition(tab.right.disconnected && !tab.right.loading && !tab.right.error.isEmpty)
    tab.right.place = try Place.parse("sftp://example.org/")
    precondition(!tab.right.disconnected)
    tab.right.history.append(tab.right.place)
    tab.right.home()
    precondition(tab.right.disconnected && tab.right.history.isEmpty && tab.right.error.isEmpty)

    let json = #"{"host":"files/start","username":"","identity":"","known_hosts":"","password_mode":false,"s3":true,"profile":"team","provider":"swift","project":"work","aws_region":"DFW"}"#
    var server = try JSONDecoder().decode(Saved.self, from: Data(json.utf8))
    precondition(server.label == "swift · files/start · team")
    server.name = "Team archive"
    let restored = try JSONDecoder().decode(Saved.self, from: JSONEncoder().encode(server))
    precondition(restored.label == "Team archive")
    let saved = try restored.place()
    precondition(saved.address == "swift://files/start" && saved.virtualFolders)
    precondition(saved.flags == ["--project", "work", "--profile", "team", "--region", "DFW"])
    for provider in ["dropbox", "gdrive", "onedrive", "business", "box"] {
        let data = #"{"host":"work/Docs","username":"","identity":"","known_hosts":"","password_mode":false,"s3":true,"provider":"\#(provider)"}"#
        let drive = try JSONDecoder().decode(Saved.self, from: Data(data.utf8)).place()
        precondition(drive.address == provider + "://work/Docs" && drive.flags.isEmpty)
    }
    for scheme in classicSchemes {
        let data = #"{"scheme":"\#(scheme)","host":"server/files","username":"dev","password_mode":true,"identity":"","known_hosts":""}"#
        let record = try JSONDecoder().decode(Saved.self, from: Data(data.utf8))
        let location = try JSONDecoder().decode(Saved.self, from: JSONEncoder().encode(record)).place()
        let unsaved = try record.place(saved: false)
        precondition(unsaved.passwordAccount == nil)
        precondition(location.passwordAccount != nil && location.passwordAccount == location.parent.passwordAccount)
        precondition(location.address == scheme + "://dev@server/files" && location.flags == ["--password"])
    }
    let sshRecord = #"{"host":"server:2222","username":"dev","password_mode":true,"identity":"","known_hosts":"trusted"}"#
    let sshServer = try JSONDecoder().decode(Saved.self, from: Data(sshRecord.utf8))
    let login = try sshServer.place()
    var draft = ConnectionDraft(restored)
    draft.name = "  Archive  "
    draft.host = "files/new"
    let edited = try draft.updating(restored, in: [sshServer, restored])
    let updatedPlace = try edited[1].place()
    precondition(edited.count == 2 && edited[0] == sshServer && edited[1].label == "Archive")
    precondition(updatedPlace.address == "swift://files/new" && updatedPlace.flags == saved.flags)
    precondition((try? draft.updating(sshServer, in: edited)) == nil)
    precondition((try? draft.updating(restored, in: edited)) == nil)
    draft.name = " "
    precondition(draft.server.label == "swift · files/new · team")
    let sshDraft = try ConnectionDraft(sshServer).server.place()
    precondition(sshDraft.passwordAccount == login.passwordAccount && sshDraft.flags == login.flags)
    let account = login.passwordAccount
    precondition(account != nil)
    var other = login
    other.savedName = "Second login"
    precondition(other.passwordAccount != account)
    other = login
    other.flags = ["--password"]
    precondition(other.passwordAccount != account)
    for root in ["sftp://dev@server", "sftp://other@server:2222", "https://dev@server:2222"] {
        other = login
        other.root = root
        precondition(other.passwordAccount != account)
        precondition(other.socket != login.socket)
    }
    let childSocket = try login.child("sub").socket
    precondition(childSocket == login.socket && login.socket.count < 104)
    var keyAlt = login
    keyAlt.flags = ["-i", "/tmp/other-key"]
    precondition(keyAlt.socket != login.socket)
    let root = fm.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("workspace-" + UUID().uuidString)
    try privateFolder(root)
    defer { try? fm.removeItem(at: root) }
    let local = Place(path: root.path)
    let a = try local.child("left"), b = try local.child("right")
    try a.makeFolder(); try b.makeFolder()
    let first = try a.child("a file"), second = try a.child("nested")
    try Data("first".utf8).write(to: first.url)
    try second.makeFolder()
    try Data("second".utf8).write(to: second.child("two").url)
    let extra = try b.child("extra")
    try Data("extra".utf8).write(to: extra.url)
    let dir = root.appendingPathComponent("queue")
    func execute(_ changes: [Change]) throws {
        try privateFolder(dir)
        try JSONEncoder().encode(Checkpoint(pending: changes))
            .write(to: dir.appendingPathComponent("queue.json"))
        try QueueModel(dir).execute()
    }
    let copies = try QueueModel(root.appendingPathComponent("copies"))
    let desk = Desk(queue: copies)
    let destination = try local.child("copies-target")
    try destination.makeFolder()
    desk.submitCopy(try Plan.build(a, destination, items: a.list(), mode: "Copy"))
    precondition(desk.preview == nil && copies.running)
    let copyDeadline = Date().addingTimeInterval(10)
    while copies.running, Date() < copyDeadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    guard !copies.running, !copies.paused,
          try digest(destination.child("nested").child("two").url) == digest(second.child("two").url)
    else { throw Problem("Folder copy did not finish") }
    try fm.removeItem(at: destination.child("a file").url)
    desk.submitCopy(try Plan.build(a, destination, items: a.list(), mode: "Copy"))
    precondition(desk.preview?.changes.count == 2 && !copies.running)

    let preview = try Plan.build(a, b, items: [], mode: "Sync")
    precondition(preview.approved(mirror: false).count == 3)
    try execute(preview.approved(mirror: false))
    let mirror = try Plan.build(a, b, items: [], mode: "Sync")
    precondition(mirror.approved(mirror: false).isEmpty && mirror.approved(mirror: true).count == 1)
    try execute(mirror.approved(mirror: true))
    precondition(!fm.fileExists(atPath: extra.path))
    let renamed = try Plan.build(a, a, items: a.list().filter(\.folder), mode: "Rename", name: "new")
    precondition(renamed.changes.contains { $0.step == .move })
    try execute(renamed.approved(mirror: false))
    precondition(!fm.fileExists(atPath: second.path))
    let renamedPath = try a.child("new").child("two").path
    precondition(fm.fileExists(atPath: renamedPath))
    let stale = try Plan.build(a, b, items: a.list().filter { !$0.folder }, mode: "Copy")
    try Data("changed".utf8).write(to: first.url)
    do { try execute(stale.approved(mirror: false)); fatalError("stale preview accepted") } catch {}
    let restore = try Plan.build(a, b, items: a.list().filter { !$0.folder }, mode: "Copy")
    try Data("dest changed".utf8).write(to: b.child("a file").url)
    do { try execute(restore.approved(mirror: false)); fatalError("changed destination accepted") } catch {}
    let paused = try QueueModel(dir)
    paused.pause()
    do { try paused.execute(); fatalError("pause ignored") } catch Halt.paused {}
    paused.cancel()
    let cleared = try QueueModel(dir)
    precondition(cleared.rows.isEmpty)
    // Add work while an earlier group is active, then verify both destination files.
    let groupDir = root.appendingPathComponent("groups")
    let scheduler = try QueueModel(groupDir)
    let sourceStamp = try first.fingerprint()
    let sourceHash = try digest(first.url)
    let groupA = try b.child("group A"), groupB = try b.child("group B")
    try scheduler.start([Change(step: .copy, target: groupA, source: first, original: sourceStamp)])
    do {
        try scheduler.start([Change(step: .copy, target: groupB, source: first, original: sourceStamp)])
    } catch {
        while scheduler.running { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        try scheduler.start([Change(step: .copy, target: groupB, source: first, original: sourceStamp)])
    }
    let deadline = Date().addingTimeInterval(10)
    while scheduler.running, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    guard !scheduler.running, !scheduler.paused, try digest(groupA.url) == sourceHash,
          try digest(groupB.url) == sourceHash else { throw Problem("Queue did not finish both groups") }
    // Local copies use O(1) metadata stamps and APFS clones; delete plans carry version stamps from list().
    let listed = try b.list()
    let groupAItem = listed.first { $0.name == "group A" }
    precondition(groupAItem?.version?.hasPrefix("local:") == true)
    let deletePlan = try Plan.build(b, a, items: listed.filter { $0.name == "group A" }, mode: "Delete")
    precondition(deletePlan.changes.count == 1 && deletePlan.changes[0].before == groupAItem?.version)
    try execute(deletePlan.approved(mirror: false))
    precondition(!fm.fileExists(atPath: groupA.path))
    // Fresh large local copy succeeds without creating a staging partial file.
    let freshLarge = try local.child("fresh-large"), freshTarget = try local.child("fresh-large-copy")
    let freshPayload = Data(repeating: 7, count: chunk + 1024)
    try freshPayload.write(to: freshLarge.url)
    let freshPlan = try Plan.build(local, local, items: try local.list().filter { $0.name == "fresh-large" }, mode: "Copy", name: "fresh-large-copy")
    try execute(freshPlan.approved(mirror: false))
    let freshMatch = try filesEqual(freshLarge.url, freshTarget.url)
    precondition(freshMatch)
    // Verify legacy SHA-256 checkpoints remain backward compatible alongside fast metadata stamps.
    let legacyMatch = try freshLarge.matches(digest(freshLarge.url))
    let versionMatch = try freshLarge.matches(freshLarge.fingerprint(), size: freshPayload.count)
    precondition(legacyMatch && versionMatch)
    // A recovered transfer shows saved bytes immediately, but only new bytes count toward speed.
    let large = try local.child("large"), output = try local.child("resumed")
    let payload = Data(repeating: 42, count: chunk + 512)
    try payload.write(to: large.url)
    let largeCopy = try Change(step: .copy, target: output, source: large, original: large.fingerprint(), size: payload.count)
    let savedPart = dir.appendingPathComponent(largeCopy.id.uuidString).appendingPathComponent("partial")
    try privateFolder(savedPart.deletingLastPathComponent())
    try payload.prefix(chunk).write(to: savedPart)
    try JSONEncoder().encode(Checkpoint(pending: [largeCopy], partial: [largeCopy.id.uuidString: digest(savedPart)]))
        .write(to: dir.appendingPathComponent("queue.json"))
    let resumed = try QueueModel(dir)
    var samples = [TransferProgress]()
    resumed.onProgressSample = { id, sample in
        if id == largeCopy.id { samples.append(sample) }
    }
    resumed.resume()
    let timeout = Date().addingTimeInterval(10)
    while resumed.running, Date() < timeout { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    resumed.onProgressSample = nil
    guard !resumed.running, !resumed.hasActiveProgress, resumed.label(for: largeCopy.id) == "Done",
          try Data(contentsOf: output.url) == payload,
          var sample = samples.first(where: { $0.bytes != nil }), sample.bytes == chunk,
          samples.contains(where: { $0.bytes == payload.count })
    else { throw Problem("Missing progress for recovered copy") }
    sample.bytes = chunk + 256
    precondition(sample.timing(total: payload.count, elapsed: .seconds(2)).hasSuffix("2s left"))
    precondition(TransferProgress("Uploading").fraction(total: payload.count) == nil)
    // An upload shows how far its tool has read the source, also when that tool is a child process.
    let reader = Process()
    reader.executableURL = URL(fileURLWithPath: "/bin/sh")
    // The outer shell waits for the inner one, which reads 4096 bytes and keeps the file open.
    reader.arguments = ["-c", #"/bin/sh -c 'exec 3<"$1"; dd bs=4096 count=1 <&3 >/dev/null 2>&1; read -r _' sh "$1"; :"#, "sh", large.path]
    let hold = Pipe()
    reader.standardInput = hold
    try reader.run()
    var seen: Int?
    let readLimit = Date().addingTimeInterval(10)
    while seen != 4096, Date() < readLimit {
        seen = UploadProbe(file: large.url, process: reader)?.bytesRead()
        usleep(10_000)
    }
    // Closing the pipe ends the inner shell's `read`, so both shells exit.
    try hold.fileHandleForWriting.close()
    reader.waitUntilExit()
    guard seen == 4096 else { throw Problem("Missing upload progress") }

    // Fast Place.check(): symlink rejection, case-collision detection, and stale-destination checks.
    let checkDir = try local.child("check-tests")
    try checkDir.makeFolder()
    let existingFile = try checkDir.child("CaseFile.txt")
    try Data("hello".utf8).write(to: existingFile.url)
    let existingFP = try existingFile.fingerprint()
    try existingFile.check(existingFP)
    try checkDir.child("missing.txt").check(nil)
    do { try checkDir.child("missing.txt").check(existingFP); fatalError("missing file accepted") } catch {}
    do { try existingFile.check(nil); fatalError("existing file accepted for nil expected") } catch {}
    do { try existingFile.check("wrong-digest"); fatalError("wrong digest accepted") } catch {}
    let subFolder = try checkDir.child("SubFolder")
    try subFolder.makeFolder()
    do { try subFolder.check(nil); fatalError("folder accepted for nil") } catch {}
    do { try subFolder.check(existingFP); fatalError("folder accepted for expected") } catch {}
    let symTarget = try checkDir.child("sym-entry")
    try fm.createSymbolicLink(atPath: symTarget.path, withDestinationPath: existingFile.path)
    do { try symTarget.check(nil); fatalError("symlink accepted for nil") } catch {}
    do { try symTarget.check(existingFP); fatalError("symlink accepted for expected") } catch {}
    let symParent = try local.child("sym-parent")
    try fm.createSymbolicLink(atPath: symParent.path, withDestinationPath: checkDir.path)
    do {
        try symParent.child("new.txt").check(nil)
        fatalError("symlink parent accepted")
    } catch {
        precondition(error.localizedDescription.contains("symbolic link"))
    }
    let lowerPath = try checkDir.child("casefile.txt")
    if fm.fileExists(atPath: lowerPath.path) {
        do {
            try lowerPath.check(nil)
            fatalError("case collision accepted")
        } catch {
            precondition(error.localizedDescription.contains("case-insensitive"))
        }
        do {
            try lowerPath.check(existingFP)
            fatalError("case collision accepted with expected digest")
        } catch {}
    }

    // Desk.droppedItems(): O(1) lstat preserves regular, folder, symlink, duplicate, and missing checks.
    let dropped = try Desk.droppedItems(for: [existingFile.url, subFolder.url, symTarget.url])
    precondition(dropped.count == 3)
    precondition(!dropped[0].1.folder && !dropped[0].1.link && dropped[0].1.size == "5")
    precondition(dropped[0].1.version?.hasPrefix("local:") == true)
    precondition(dropped[1].1.folder && !dropped[1].1.link)
    precondition(dropped[2].1.link)
    do { _ = try Desk.droppedItems(for: [existingFile.url, existingFile.url]); fatalError("duplicate drop accepted") } catch {}
    do { _ = try Desk.droppedItems(for: [checkDir.child("nope.txt").url]); fatalError("missing drop accepted") } catch {}

    // WAL crash-recovery replay (completed ops, verified move copy, partial progress, and torn trailing line).
    let walDir = root.appendingPathComponent("wal-recovery")
    try privateFolder(walDir)
    let walSrc = try local.child("wal-src"), walDst = try local.child("wal-dst")
    try walSrc.makeFolder(); try walDst.makeFolder()
    let wf1 = try walSrc.child("m1.txt"), wf2 = try walSrc.child("m2.txt")
    try Data("move-one".utf8).write(to: wf1.url)
    try Data("move-two".utf8).write(to: wf2.url)
    let wt1 = try walDst.child("m1.txt")
    let wh1 = try wf1.fingerprint(), wh2 = try wf2.fingerprint()
    let walBatch = UUID()
    let cCopy1 = Change(batch: walBatch, step: .copy, target: wt1, source: wf1, original: wh1, size: 8)
    let cDelBad = Change(batch: walBatch, step: .delete, target: wf2, before: "stale-hash-forces-stop")
    let cDel1 = Change(batch: walBatch, step: .delete, target: wf1, before: wh1, movedTo: wt1)
    try JSONEncoder().encode(Checkpoint(pending: [cCopy1, cDelBad, cDel1]))
        .write(to: walDir.appendingPathComponent("queue.json"))
    // cCopy1 finishes (writing verified+finish to queue.journal), then cDelBad deterministically halts before cDel1.
    do { try QueueModel(walDir).execute(); fatalError("expected mid-batch failure") } catch {}
    let journalPath = walDir.appendingPathComponent("queue.journal")
    precondition(fm.fileExists(atPath: journalPath.path))
    // Simulate torn trailing write during crash.
    let jfh = try FileHandle(forWritingTo: journalPath)
    try jfh.seekToEnd()
    try jfh.write(contentsOf: Data("{\"op\":\"f\",\"id\":\"torn-crash".utf8))
    try jfh.close()
    // Reopen queue: cCopy1 must be replayed as finished, cDel1 must have its verifiedCopy from WAL!
    let walRecovered = try QueueModel(walDir)
    precondition(walRecovered.paused)
    precondition(walRecovered.rows.count == 2)
    precondition(!walRecovered.rows.contains(where: { $0.id == cCopy1.id }))
    let wt1Stamp = try wt1.fingerprint()
    precondition(walRecovered.rows.first(where: { $0.id == cDel1.id })?.verifiedCopy == wt1Stamp)
    // Fix cDelBad's expected hash and finish recovery cleanly (including verified move deletion of wf1).
    let fixedRows = walRecovered.rows.map { row -> Change in
        var r = row
        if r.id == cDelBad.id { r.before = wh2 }
        return r
    }
    try JSONEncoder().encode(Checkpoint(pending: fixedRows))
        .write(to: walDir.appendingPathComponent("queue.json"))
    try QueueModel(walDir).execute()
    precondition(!fm.fileExists(atPath: wf1.path) && !fm.fileExists(atPath: wf2.path))
    let wt1After = try wt1.fingerprint()
    precondition(wt1After == wt1Stamp)

    // Resume correctness when saved partial is corrupted (must restart from 0 and verify exact output).
    let corruptOut = try local.child("corrupt-resumed")
    let corruptDir = root.appendingPathComponent("corrupt-resume-q")
    let corruptChange = try Change(step: .copy, target: corruptOut, source: large, original: large.fingerprint(), size: payload.count)
    let corruptPart = corruptDir.appendingPathComponent(corruptChange.id.uuidString).appendingPathComponent("partial")
    try privateFolder(corruptPart.deletingLastPathComponent())
    try Data(repeating: 99, count: chunk).write(to: corruptPart)
    try JSONEncoder().encode(Checkpoint(pending: [corruptChange], partial: [corruptChange.id.uuidString: "invalid-stamp"]))
        .write(to: corruptDir.appendingPathComponent("queue.json"))
    try QueueModel(corruptDir).execute()
    let corruptData = try Data(contentsOf: corruptOut.url)
    precondition(corruptData == payload)

    // 500-file local copy latency regression check.
    let perfSrc = try local.child("perf-src"), perfDst = try local.child("perf-dst")
    try perfSrc.makeFolder(); try perfDst.makeFolder()
    let kb1 = Data(repeating: 0x5A, count: 1024)
    for i in 0 ..< 500 {
        let p = try perfSrc.child(String(format: "p_%04d.txt", i)).path
        let fd = Darwin.open(p, O_CREAT | O_WRONLY | O_TRUNC, 0o644)
        precondition(fd >= 0)
        _ = kb1.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!, $0.count) }
        Darwin.close(fd)
    }
    let perfStart = ContinuousClock.now
    let perfPlan = try Plan.build(perfSrc, perfDst, items: perfSrc.list(sorted: false), mode: "Copy")
    let perfQ = root.appendingPathComponent("perf-q")
    try privateFolder(perfQ)
    try JSONEncoder().encode(Checkpoint(pending: perfPlan.changes))
        .write(to: perfQ.appendingPathComponent("queue.json"))
    try QueueModel(perfQ).execute()
    let perfElapsed = perfStart.duration(to: .now)
    let perfCount = try perfDst.list(sorted: false).count
    precondition(perfCount == 500)
    precondition(perfElapsed < .seconds(5), "500-file copy took too long: \(perfElapsed)")

    // Metadata-first remote planning: zero network calls for Delete, Copy, and Sync when Item.version is present.
    let legacyItem = try JSONDecoder().decode(Item.self, from: Data(#"{"name":"old","folder":false,"size":"5","link":false}"#.utf8))
    precondition(legacyItem.versionToken == nil)
    let versionedItem = try JSONDecoder().decode(Item.self, from: Data(#"{"name":"f","folder":false,"size":"5","link":false,"version":"sftp:5:644:Dec-28-04:15"}"#.utf8))
    precondition(versionedItem.versionToken == "sftp:5:644:Dec-28-04:15")
    let fakeRemote = try Place.parse("sftp://unreachable.invalid/dir")
    let fakeS3 = try Place.parse("s3://unreachable-bucket/dir")
    precondition(itemDate(versionedItem, place: fakeRemote) != nil)
    precondition(itemDate(Item(name: "s", folder: false, size: "5", version: "sftp:5:Dec 28 04:15"), place: fakeRemote) != nil)
    precondition(itemDate(Item(name: "y", folder: false, size: "5", version: "sftp:5:644:Dec-28-2024"), place: fakeRemote) != nil)
    precondition(itemDate(Item(name: "m", folder: false, size: "5", version: "ftp:5:20261228041530"), place: fakeRemote) != nil)
    precondition(itemDate(Item(name: "fl", folder: false, size: "5", version: "ftp:5:Dec-28-04:15"), place: fakeRemote) != nil)
    precondition(itemDate(Item(name: "c", folder: false, size: "5", version: "cloud:5:2026-12-28T04:15:30Z"), place: fakeRemote) != nil)
    precondition(itemDate(Item(name: "d", folder: false, size: "5", version: "drive:5:2026-12-28T04:15:30.123456Z:id1"), place: fakeRemote) != nil)
    precondition(itemDate(Item(name: "w", folder: false, size: "5", version: "dav:5:Mon, 28 Dec 2026 04:15:00 GMT|\"e1\""), place: fakeRemote) != nil)
    let etag = try md5ETag(first.url)
    precondition(isSinglePartETag(etag) && !isSinglePartETag("\"abc-2\""))
    let delPlan = try Plan.build(fakeRemote, a, items: [versionedItem], mode: "Delete")
    precondition(delPlan.changes.count == 1 && delPlan.changes[0].step == .delete && delPlan.changes[0].before == versionedItem.versionToken)
    var dlPlan = Plan(title: "Copy")
    try dlPlan.compare(fakeRemote, a, items: [versionedItem], existing: [])
    precondition(dlPlan.changes.count == 1 && dlPlan.changes[0].step == .copy && dlPlan.changes[0].original == versionedItem.versionToken)
    let firstAttr = try fm.attributesOfItem(atPath: first.path)
    let firstSize = String((firstAttr[.size] as? NSNumber)?.intValue ?? 0)
    let nowFmt = DateFormatter()
    nowFmt.locale = Locale(identifier: "en_US_POSIX")
    nowFmt.timeZone = TimeZone.current
    nowFmt.dateFormat = "MMM-d-HH:mm"
    let freshRemoteItem = Item(name: "a file", folder: false, size: firstSize, version: "sftp:\(firstSize):644:\(nowFmt.string(from: Date()))")
    let localItems = try a.list().filter { !$0.folder }
    var unchangedSync = Plan(title: "Sync", sync: true)
    try unchangedSync.compare(a, fakeRemote, items: localItems, existing: [freshRemoteItem])
    precondition(unchangedSync.changes.isEmpty)
    let diffSizeRemoteItem = Item(name: "a file", folder: false, size: "9999", version: "sftp:9999:644:\(nowFmt.string(from: Date()))")
    var changedSync = Plan(title: "Sync", sync: true)
    try changedSync.compare(a, fakeRemote, items: localItems, existing: [diffSizeRemoteItem])
    precondition(changedSync.changes.count == 1 && changedSync.changes[0].step == .replace && changedSync.changes[0].before == diffSizeRemoteItem.versionToken)
    let s3SameItem = Item(name: "a file", folder: false, size: firstSize, version: etag)
    var s3Sync = Plan(title: "Sync", sync: true)
    try s3Sync.compare(a, fakeS3, items: localItems, existing: [s3SameItem])
    precondition(s3Sync.changes.isEmpty)

    // Regression: SFTP v3 Unix epoch timestamps in itemDate() + Local -> SFTP Sync (small & >8 MB)
    do {
        let epItem = Item(name: "f", folder: false, size: "4096", version: "sftp:4096:644:1700000123")
        guard let epDate = itemDate(epItem, place: fakeRemote) else { fatalError("SFTP epoch not parsed") }
        precondition(epDate.date.timeIntervalSince1970 == 1_700_000_123 && epDate.tolerance == 2)
        let suidEp = Item(name: "s", folder: false, size: "100", version: "sftp:100::1700000123")
        precondition(itemDate(suidEp, place: fakeRemote)?.date.timeIntervalSince1970 == 1_700_000_123)
        let zeroEp = Item(name: "z", folder: false, size: "100", version: "sftp:100:644:0")
        precondition(itemDate(zeroEp, place: fakeRemote) == nil)

        let nowSec = Int(Date().timeIntervalSince1970)
        let epochMatchRemote = Item(name: "a file", folder: false, size: firstSize, version: "sftp:\(firstSize):644:\(nowSec)")
        var epochUnchanged = Plan(title: "Sync", sync: true)
        try epochUnchanged.compare(a, fakeRemote, items: localItems, existing: [epochMatchRemote])
        precondition(epochUnchanged.changes.isEmpty)

        // >8 MB unchanged file with SFTP v3 epoch timestamp must NOT be marked .replace
        let bigLocalItem = Item(
            name: "big.bin",
            folder: false,
            size: "\(chunk + 1024)",
            version: "local:\(chunk + 1024):\(nowSec).0:1",
            modified: Date(timeIntervalSince1970: Double(nowSec))
        )
        let bigRemoteEpoch = Item(
            name: "big.bin",
            folder: false,
            size: "\(chunk + 1024)",
            version: "sftp:\(chunk + 1024):644:\(nowSec)"
        )
        var bigEpochSync = Plan(title: "Sync", sync: true)
        try bigEpochSync.compare(a, fakeRemote, items: [bigLocalItem], existing: [bigRemoteEpoch])
        precondition(bigEpochSync.changes.isEmpty)

        // Modified local file (same size, newer mtime by +10s) MUST still produce .replace
        let olderRemoteEpoch = Item(name: "a file", folder: false, size: firstSize, version: "sftp:\(firstSize):644:\(nowSec - 10)")
        var epochModified = Plan(title: "Sync", sync: true)
        try epochModified.compare(a, fakeRemote, items: localItems, existing: [olderRemoteEpoch])
        precondition(epochModified.changes.count == 1 && epochModified.changes[0].step == .replace)
    }

    // Regression: S3 LastModified ISO-8601 parsing, Item Codable + buildTree forwarding, and multipart >8 MB Sync
    do {
        let isoSamples = [
            "1970-01-01T00:00:00Z",
            "2024-02-29T23:59:59.500Z",
            "2026-01-01T00:00:00.000Z",
            "2026-12-28T04:15:30.123456Z",
            "2026-06-15T12:34:56+00:00",
            "2026-06-15T12:34:56-05:30",
        ]
        let refFmtFrac = ISO8601DateFormatter()
        refFmtFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let refFmtPlain = ISO8601DateFormatter()
        refFmtPlain.formatOptions = [.withInternetDateTime]
        for s in isoSamples {
            let parsed = parseISO8601Date(s)
            let expected = refFmtFrac.date(from: s) ?? refFmtPlain.date(from: s)
            precondition(parsed != nil && expected != nil && abs(parsed!.timeIntervalSince1970 - expected!.timeIntervalSince1970) < 0.001, "ISO-8601 mismatch for \(s)")
        }
        precondition(parseISO8601Date("") == nil)

        // JSON decoding of Entry with and without "modified" + buildTree forwarding
        let s3Json = #"{"name":"sub/video.bin","folder":false,"size":"9437184","version":"\"0123456789abcdef0123456789abcdef-2\"","modified":"2026-12-28T04:15:30.000Z"}"#
        let decodedS3 = try JSONDecoder().decode(Item.self, from: Data(s3Json.utf8))
        precondition(decodedS3.modified != nil)
        let roundTripS3 = try JSONDecoder().decode(Item.self, from: JSONEncoder().encode(decodedS3))
        precondition(roundTripS3.modified != nil && abs(roundTripS3.modified!.timeIntervalSince1970 - decodedS3.modified!.timeIntervalSince1970) < 0.01)
        let treeBuilt = Place.buildTree(from: [decodedS3])
        precondition(treeBuilt?["sub"]?.first?.modified == decodedS3.modified)

        // Multipart >8 MB S3 Sync: unchanged skips in both directions; modified triggers .replace
        let nowDate = Date()
        let bigSize = "\(chunk + 2048)"
        let localBig = Item(name: "video.bin", folder: false, size: bigSize, version: "local:\(bigSize):1.0:1", modified: nowDate)
        let s3MultipartSame = Item(
            name: "video.bin",
            folder: false,
            size: bigSize,
            version: "\"0123456789abcdef0123456789abcdef-2\"",
            modified: nowDate
        )
        var s3UpUnchanged = Plan(title: "Sync", sync: true)
        try s3UpUnchanged.compare(a, fakeS3, items: [localBig], existing: [s3MultipartSame])
        precondition(s3UpUnchanged.changes.isEmpty)

        var s3DownUnchanged = Plan(title: "Sync", sync: true)
        try s3DownUnchanged.compare(fakeS3, a, items: [s3MultipartSame], existing: [localBig])
        precondition(s3DownUnchanged.changes.isEmpty)

        // Local modified (+10s) -> Upload Sync must replace
        let localBigNewer = Item(name: "video.bin", folder: false, size: bigSize, version: "local:\(bigSize):2.0:1", modified: nowDate.addingTimeInterval(10))
        var s3UpModified = Plan(title: "Sync", sync: true)
        try s3UpModified.compare(a, fakeS3, items: [localBigNewer], existing: [s3MultipartSame])
        precondition(s3UpModified.changes.count == 1 && s3UpModified.changes[0].step == .replace)

        // Remote modified (+10s) -> Download Sync must replace
        let s3MultipartNewer = Item(
            name: "video.bin",
            folder: false,
            size: bigSize,
            version: "\"fedcba9876543210fedcba9876543210-2\"",
            modified: nowDate.addingTimeInterval(10)
        )
        var s3DownModified = Plan(title: "Sync", sync: true)
        try s3DownModified.compare(fakeS3, a, items: [s3MultipartNewer], existing: [localBig])
        precondition(s3DownModified.changes.count == 1 && s3DownModified.changes[0].step == .replace)

        // Single-part S3 object with mismatched MD5 ETag MUST still replace even when LastModified matches
        let s3SingleMismatch = Item(
            name: "a file",
            folder: false,
            size: firstSize,
            version: "\"00000000000000000000000000000000\"",
            modified: nowDate.addingTimeInterval(60)
        )
        var s3SingleSync = Plan(title: "Sync", sync: true)
        try s3SingleSync.compare(a, fakeS3, items: localItems, existing: [s3SingleMismatch])
        precondition(s3SingleSync.changes.count == 1 && s3SingleSync.changes[0].step == .replace)
    }

    // Regression: cached sorting, filtering, precomputed Item fields, and listIdentity on PaneModel
    do {
        let pane = PaneModel()
        let rawItems = [
            Item(name: "file10.txt", folder: false, size: "200", mode: "644"),
            Item(name: ".secret", folder: false, size: "50", mode: "600"),
            Item(name: "file2.txt", folder: false, size: "200", mode: "644"),
            Item(name: "alpha", folder: true, size: "0"),
            Item(name: "zeta", folder: true, size: "0"),
            Item(name: "small.txt", folder: false, size: "10", mode: "755"),
            Item(name: "big.txt", folder: false, size: "5000", mode: "600"),
        ]
        let prepared = Item.prepare(rawItems, alreadySorted: false, formatSizes: true)
        precondition(prepared.allSatisfy { $0.nameOrder >= 0 })
        precondition(prepared.first(where: { $0.name == "big.txt" })?.sizeInt == 5000)
        precondition(prepared.first(where: { $0.name == "big.txt" })?.formattedSize ==
            ByteCountFormatter.string(fromByteCount: 5000, countStyle: .file))
        pane.entries = prepared
        // Default: hidden excluded, folders first, natural name asc
        precondition(pane.visible.map(\.name) == ["alpha", "zeta", "big.txt", "file2.txt", "file10.txt", "small.txt"])
        let idNameAsc = pane.listIdentity
        // Name descending: folders still first, reversed within folders and files
        pane.toggleSort(bySize: false)
        precondition(pane.visible.map(\.name) == ["zeta", "alpha", "small.txt", "file10.txt", "file2.txt", "big.txt"])
        precondition(pane.listIdentity != idNameAsc)
        // Size ascending: folders first, then files by size asc with natural name tie-break
        pane.toggleSort(bySize: true)
        precondition(pane.visible.map(\.name) == ["alpha", "zeta", "small.txt", "file2.txt", "file10.txt", "big.txt"])
        let idSizeAsc = pane.listIdentity
        // Size descending: folders first (desc name), then files by size desc with desc name tie-break
        pane.toggleSort(bySize: true)
        precondition(pane.visible.map(\.name) == ["zeta", "alpha", "big.txt", "file10.txt", "file2.txt", "small.txt"])
        precondition(pane.listIdentity != idSizeAsc)
        // Show hidden & filter
        pane.showHidden = true
        precondition(pane.visible.contains { $0.name == ".secret" })
        pane.query = "file"
        precondition(pane.visible.map(\.name) == ["file10.txt", "file2.txt"])
        // Indexed lookup helpers
        precondition(pane.item(for: "Fbig.txt")?.name == "big.txt")
        precondition(pane.hasEditable(in: ["Dalpha", "Fbig.txt"]))
        precondition(!pane.hasEditable(in: ["Dalpha"]))
    }

    // Regression: PermissionSummary bitmask equivalence against reference octal formatting
    do {
        let modes = ["000", "400", "600", "640", "644", "750", "755", "777", "123", "504"]
        let items = modes.enumerated().map { idx, m in
            Item(name: "f\(idx)", folder: false, size: "10", mode: m)
        }
        let targets = items.map(PermissionTarget.init)
        func refProposed(_ item: Item, mode: String, changes: [Int: Bool]) -> String {
            var bits = Int(mode.isEmpty ? item.mode ?? "" : mode, radix: 8) ?? 0
            for (mask, enabled) in changes { bits = enabled ? bits | mask : bits & ~mask }
            return String(format: "%03o", bits)
        }
        let cases: [(String, [Int: Bool])] = [
            ("", [:]),
            ("", [0o400: true, 0o002: false]),
            ("", [0o100: true, 0o040: false, 0o001: true]),
            ("750", [:]),
            ("644", [0o111: true, 0o004: false]),
            ("999", [0o400: true]),
        ]
        for (mode, changes) in cases {
            let summary = PermissionSummary.compute(targets: targets, mode: mode, changes: changes)
            let refUpdates = items.filter { refProposed($0, mode: mode, changes: changes) != $0.mode }.count
            precondition(summary.updateCount == refUpdates)
            for row in 0..<3 {
                for col in 0..<3 {
                    let mask = 1 << (8 - row * 3 - col)
                    let refCount = items.filter { (Int(refProposed($0, mode: mode, changes: changes), radix: 8) ?? 0) & mask != 0 }.count
                    precondition(summary.bitCount(row: row, column: col) == refCount)
                }
            }
            for target in targets {
                let bits = ((summary.overrideBits ?? target.baseBits) | summary.setMask) & ~summary.clearMask
                precondition(formatOctal3(bits) == refProposed(target.item, mode: mode, changes: changes))
            }
        }
    }

    // Regression: Desk.scan() fast-path avoids redundant SHA-256 when unchanged and detects edits
    do {
        let scanQueue = try QueueModel(root.appendingPathComponent("scan-queue"))
        let scanDesk = Desk(queue: scanQueue)
        // Idle scan with empty edits is a no-op
        scanDesk.scan()
        precondition(scanDesk.scanHashCount == 0 && scanDesk.changed.isEmpty)

        var edit = Edit(source: try local.child("edited.txt"), baseline: "b", saved: "")
        try privateFolder(edit.url.deletingLastPathComponent())
        defer { try? fm.removeItem(at: edit.url.deletingLastPathComponent()) }
        try Data("original-content".utf8).write(to: edit.url)
        edit.saved = try digest(edit.url)
        scanDesk.edits = [edit]

        func runScanAndWait() {
            scanDesk.scan()
            let end = Date().addingTimeInterval(2)
            while Date() < end {
                RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                if scanDesk.scanHashCount > 0 { break }
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }

        // First scan hashes once and caches FileStamp
        runScanAndWait()
        precondition(scanDesk.changed.isEmpty && scanDesk.scanHashCount == 1)
        // Subsequent idle scans skip SHA-256 completely
        for _ in 0..<3 {
            scanDesk.scan()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        }
        precondition(scanDesk.changed.isEmpty && scanDesk.scanHashCount == 1)

        // Modifying the file changes size/mtime -> triggers hash and detects change
        try Data("modified-content-longer".utf8).write(to: edit.url)
        let prevHashes = scanDesk.scanHashCount
        scanDesk.scan()
        let changeDeadline = Date().addingTimeInterval(2)
        while scanDesk.scanHashCount == prevHashes, Date() < changeDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(scanDesk.changed == [edit.id] && scanDesk.scanHashCount == 2)

        // Another scan without further changes reuses cached "changed" result without re-hashing
        scanDesk.scan()
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        precondition(scanDesk.changed == [edit.id] && scanDesk.scanHashCount == 2)

        // Reverting via atomic replacement changes inode/size -> triggers hash and clears changed
        try Data("original-content".utf8).write(to: edit.url, options: .atomic)
        let prevHashes2 = scanDesk.scanHashCount
        scanDesk.scan()
        let revertDeadline = Date().addingTimeInterval(2)
        while scanDesk.scanHashCount == prevHashes2, Date() < revertDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        precondition(scanDesk.changed.isEmpty && scanDesk.scanHashCount == 3)
    }

    // Regression: deep tree listing reconstruction, parallel prefetcher, early cancellation, and bad conditions.
    do {
        // 1. supportsDeepList matches SFTP, object stores & cloud drives
        for scheme in ["sftp", "s3", "azure", "swift", "rackspace", "dropbox", "gdrive", "onedrive", "business", "box"] {
            let p = try Place.parse("\(scheme)://bucket/dir")
            precondition(p.supportsDeepList, "Expected supportsDeepList for \(scheme)")
        }
        for scheme in ["ftp", "ftps", "ftpsi", "http", "https"] {
            let p = try Place.parse("\(scheme)://host/dir")
            precondition(!p.supportsDeepList, "Expected !supportsDeepList for \(scheme)")
            precondition(p.listTree() == nil)
        }
        precondition(!local.supportsDeepList && local.listTree() == nil)

        // 2. Place.buildTree synthesizes implicit parents, deduplicates folders, preserves empty folders/versions/links/conflicts
        let flat: [Item] = [
            Item(name: "z.txt", folder: false, size: "1", version: "\"ez\""),
            Item(name: "a/b/c.txt", folder: false, size: "12", version: "\"ec\""),
            Item(name: "a", folder: true, size: ""),
            Item(name: "a/empty", folder: true, size: ""),
            Item(name: "clash", folder: false, size: "5", version: "\"e1\""),
            Item(name: "clash/inner.txt", folder: false, size: "3", version: "\"e2\""),
            Item(name: "a/link", folder: false, size: "0", link: true),
        ]
        guard let built = Place.buildTree(from: flat) else { fatalError("buildTree failed on valid tree") }
        precondition(built[""]?.map(\.name) == ["a", "clash", "clash", "z.txt"])
        precondition(built[""]?[0].folder == true && built[""]?[1].folder == true && built[""]?[2].folder == false)
        precondition(built["a"]?.map(\.name) == ["b", "empty", "link"])
        precondition(built["a"]?[2].link == true)
        precondition(built["a/empty"] == [])
        precondition(built["a/b"]?.count == 1 && built["a/b"]?[0].name == "c.txt" && built["a/b"]?[0].version == "\"ec\"")
        precondition(built["clash"]?.count == 1 && built["clash"]?[0].name == "inner.txt")
        // Unsafe paths rejected cleanly
        precondition(Place.buildTree(from: [Item(name: "../escape", folder: false, size: "1")]) == nil)
        precondition(Place.buildTree(from: [Item(name: "/leading", folder: false, size: "1")]) == nil)
        precondition(Place.buildTree(from: [Item(name: "trailing/", folder: true, size: "")]) == nil)
        precondition(Place.buildTree(from: [Item(name: "a//b", folder: false, size: "1")]) == nil)

        // 3. TreePrefetcher: early cancellation on symlink in Delete (failOnLink: true)
        let synthRoot = try Place.parse("sftp://synthetic.invalid/root")
        var synthTree = [Place: [Item]]()
        var topItems = [Item]()
        for i in 0 ..< 40 {
            let name = String(format: "d_%02d", i)
            topItems.append(Item(name: name, folder: true, size: ""))
            let sub = try synthRoot.child(name)
            if i == 0 {
                synthTree[sub] = [Item(name: "bad-link", folder: false, size: "0", link: true)]
            } else {
                synthTree[sub] = [Item(name: "ok.txt", folder: false, size: "5", version: "sftp:5:644:Jan-1-00:00")]
            }
        }
        synthTree[synthRoot] = topItems
        let linkPrefetcher = TreePrefetcher(maxWorkers: 4, failOnLink: true, listFn: { place, _ in
            if place.leaf != "d_00" && place != synthRoot {
                usleep(40_000)
            }
            return synthTree[place] ?? []
        })
        do {
            _ = try linkPrefetcher.run(roots: [synthRoot])
            fatalError("Expected symlink error during Delete prefetch")
        } catch {
            precondition(error.localizedDescription == "Cannot recursively remove a folder containing links.")
            precondition(linkPrefetcher.listedCount < 35, "Expected early cancellation, got \(linkPrefetcher.listedCount)")
        }

        // 4. TreePrefetcher: dropped connection mid-prefetch propagates cleanly with zero hang & early abort
        let dropLock = NSLock()
        var dropCalls = 0
        let dropPrefetcher = TreePrefetcher(maxWorkers: 4, failOnLink: false, listFn: { place, _ in
            let n: Int = dropLock.withLock { dropCalls += 1; return dropCalls }
            if n >= 4 { throw Problem("Connection closed by remote host") }
            if place != synthRoot { usleep(30_000) }
            return synthTree[place] ?? []
        })
        do {
            _ = try dropPrefetcher.run(roots: [synthRoot])
            fatalError("Expected dropped connection error")
        } catch {
            precondition(error.localizedDescription.contains("Connection closed"))
            precondition(dropCalls < 30, "Expected early cancellation on drop, got \(dropCalls)")
        }

        // 5. TreePrefetcher: shouldDescend skips unrelated subtrees
        let filteredPrefetcher = TreePrefetcher(
            maxWorkers: 4,
            failOnLink: false,
            shouldDescend: { $0.leaf == "d_01" || $0.leaf == "d_02" },
            listFn: { place, _ in synthTree[place] ?? [] }
        )
        let filteredCache = try filteredPrefetcher.run(roots: [synthRoot])
        precondition(filteredCache.count == 3) // synthRoot + d_01 + d_02

        // 6. Local bad conditions via Plan.build: nested symlink (Delete throws, Copy -> conflict), Swift empty folder, deterministic ordering
        let treeTest = try local.child("tree-plan-tests")
        try treeTest.makeFolder()
        let nestedSrc = try treeTest.child("src")
        let nestedDst = try treeTest.child("dst")
        try nestedSrc.makeFolder(); try nestedDst.makeFolder()
        let dirA = try nestedSrc.child("alpha")
        let dirB = try dirA.child("beta")
        let dirEmpty = try nestedSrc.child("empty-dir")
        try dirA.makeFolder(); try dirB.makeFolder(); try dirEmpty.makeFolder()
        try Data("one".utf8).write(to: dirA.child("f1.txt").url)
        try Data("two".utf8).write(to: dirB.child("f2.txt").url)

        // Copy ordering: mkdir alpha before mkdir alpha/beta before copy f2.txt
        let copyTreePlan = try Plan.build(nestedSrc, nestedDst, items: nestedSrc.list(sorted: true), mode: "Copy")
        let mkdirA = copyTreePlan.changes.firstIndex { $0.step == .mkdir && $0.target.path == (try? nestedDst.child("alpha").path) }
        let mkdirB = copyTreePlan.changes.firstIndex { $0.step == .mkdir && $0.target.path == (try? nestedDst.child("alpha").child("beta").path) }
        let copyF2 = copyTreePlan.changes.firstIndex { $0.step == .copy && $0.target.path == (try? nestedDst.child("alpha").child("beta").child("f2.txt").path) }
        precondition(mkdirA != nil && mkdirB != nil && copyF2 != nil && mkdirA! < mkdirB! && mkdirB! < copyF2!)

        // Delete ordering: delete f2.txt before rmdir beta before rmdir alpha
        let delTreePlan = try Plan.build(nestedSrc, nestedDst, items: nestedSrc.list(sorted: true), mode: "Delete")
        let delF2 = delTreePlan.changes.firstIndex { $0.step == .delete && $0.target.path == (try? dirB.child("f2.txt").path) }
        let rmdirB = delTreePlan.changes.firstIndex { $0.step == .rmdir && $0.target.path == dirB.path }
        let rmdirA = delTreePlan.changes.firstIndex { $0.step == .rmdir && $0.target.path == dirA.path }
        precondition(delF2 != nil && rmdirB != nil && rmdirA != nil && delF2! < rmdirB! && rmdirB! < rmdirA!)

        // Empty subfolder on Swift/virtualFolders throws exact error
        let swiftDest = try Place.parse("swift://container/dest", flags: ["--profile", "test"])
        precondition(swiftDest.virtualFolders)
        var swiftPlan = Plan(title: "Copy")
        do {
            try swiftPlan.compare(nestedSrc, swiftDest, items: nestedSrc.list(sorted: true), existing: [])
            fatalError("Expected Swift empty folder error")
        } catch {
            precondition(error.localizedDescription == "Swift cannot represent empty folders. Choose files or a populated folder.")
        }

        // Nested symlink inside folder: Delete throws, Copy records conflict
        let nestedSym = try dirB.child("sym.txt")
        try fm.createSymbolicLink(atPath: nestedSym.path, withDestinationPath: dirA.child("f1.txt").path)
        do {
            _ = try Plan.build(nestedSrc, nestedDst, items: nestedSrc.list(sorted: true), mode: "Delete")
            fatalError("Expected Delete to reject nested symlink")
        } catch {
            precondition(error.localizedDescription == "Cannot recursively remove a folder containing links.")
        }
        let copyWithSym = try Plan.build(nestedSrc, nestedDst, items: nestedSrc.list(sorted: true), mode: "Copy")
        precondition(copyWithSym.conflicts && copyWithSym.changes.contains { $0.step == .conflict && $0.target.leaf == "sym.txt" })
    }

    // Regression: O(1) remote Place.check(nil) eligibility, error classification, depth-ordered mkdir/rmdir, and batch models
    do {
        for addr in [
            "s3://bucket/dir/file.txt",
            "sftp://box/dir/file.txt",
            "sftp://box/~/notes.txt",
            "https://dav.example/dir/file.txt",
            "ftp://user@host/dir/file.txt",
            "azure://container/dir/file.txt",
            "dropbox://work/dir/file.txt",
        ] {
            let p = try Place.parse(addr)
            precondition(p.supportsO1VersionCheck, "Expected O(1) version check for \(addr)")
        }
        for addr in [
            "sftp://box/dir/file*.txt",
            "sftp://box/dir/a?b",
            "sftp://box/dir/a[1]",
            "sftp://box/dir/a\\b",
            "sftp://box/",
            "sftp://box/~",
        ] {
            let p = try Place.parse(addr)
            precondition(!p.supportsO1VersionCheck, "Expected fallback for \(addr)")
        }
        precondition(!local.supportsO1VersionCheck)
        precondition(Place.isRemoteConflictError("Not a regular file"))
        precondition(Place.isRemoteConflictError("Expected a regular remote object."))
        precondition(Place.isRemoteNotFoundError("Remote file not found"))
        precondition(Place.isRemoteNotFoundError("S3 object or bucket not found (404)."))
        precondition(Place.isRemoteNotFoundError("WebDAV PROPFIND failed (404 Not Found)."))
        precondition(Place.isRemoteNotFoundError("550 No such file or directory."))
        precondition(!Place.isRemoteNotFoundError("550 Permission denied"))
        precondition(!Place.isRemoteNotFoundError("Access denied"))

        precondition(pathDepth("/") == 0 && pathDepth("/a") == 1 && pathDepth("/a/b/c") == 3 && pathDepth("/~/sub/deep") == 3)

        // Depth-ordered mkdir (shallower first even when queued out of order) and rmdir (deepest first even when queued out of order)
        let depthRoot = try local.child("depth-order")
        let d1 = try depthRoot.child("a")
        let d2 = try depthRoot.child("b")
        let d2sub = try d2.child("c")
        let outOfOrderMkdir = [
            Change(step: .mkdir, target: d2sub),
            Change(step: .mkdir, target: d2),
            Change(step: .mkdir, target: d1),
            Change(step: .mkdir, target: depthRoot),
        ]
        try execute(outOfOrderMkdir)
        precondition(fm.fileExists(atPath: d2sub.path) && fm.fileExists(atPath: d1.path))

        let outOfOrderRmdir = [
            Change(step: .rmdir, target: depthRoot),
            Change(step: .rmdir, target: d2),
            Change(step: .rmdir, target: d1),
            Change(step: .rmdir, target: d2sub),
        ]
        try execute(outOfOrderRmdir)
        precondition(!fm.fileExists(atPath: depthRoot.path))

        // BatchReport / BatchVersion decoding and applyPermissionBatch unsafe-name attribution
        let report = try JSONDecoder().decode(BatchReport.self, from: Data(#"{"completed":2,"failures":[{"index":1,"message":"denied"}]}"#.utf8))
        precondition(report.completed == 2 && report.failures.count == 1 && report.failures[0].index == 1)
        let vers = try JSONDecoder().decode([BatchVersion].self, from: Data(#"[{"ok":true,"etag":"e1","size":5,"error":""},{"ok":false,"etag":"","size":0,"error":"Remote file not found"}]"#.utf8))
        precondition(vers.count == 2 && vers[0].ok && !vers[1].ok)
        let (emptyFailed, emptyReason) = applyPermissionBatch(parent: fakeRemote, batch: [])
        precondition(emptyFailed.isEmpty && emptyReason.isEmpty)
        let badTarget = PermissionTarget(Item(name: "../escape", folder: false, size: "1", mode: "644"))
        let (badFailed, badReason) = applyPermissionBatch(parent: fakeRemote, batch: [(badTarget, "600")])
        precondition(badFailed.count == 1 && badFailed[0].item.name == "../escape" && !badReason.isEmpty)

        // Regression: SFTP small-file queue batch eligibility (size cap, partials, globs, direct/relay/move)
        let batchQDir = root.appendingPathComponent("sftp-batch-elig")
        let batchQ = try QueueModel(batchQDir)
        let sftpA = try Place.parse("sftp://box/dir/a.bin")
        let sftpB = try Place.parse("sftp://other/dir/b.bin")
        let sftpGlob = try Place.parse("sftp://box/dir/file*.bin")
        let localFile = try a.child("local.bin")
        // Eligible small upload & download (including 0-byte and exact 2 MB boundary)
        let okUp0 = Change(step: .copy, target: sftpA, source: localFile, size: 0)
        let okUp2M = Change(step: .replace, target: sftpA, source: localFile, before: "sftp:1:644:10", size: sftpBatchMaxFileSize)
        let okDl0 = Change(step: .copy, target: localFile, source: sftpA, size: 0)
        let okDl2M = Change(step: .replace, target: localFile, source: sftpA, before: "local:1:1.0:1", size: sftpBatchMaxFileSize)
        precondition(batchQ.isEligibleSftpUpload(okUp0) && batchQ.isEligibleSftpUpload(okUp2M))
        precondition(!batchQ.isEligibleSftpDownload(okUp0))
        precondition(batchQ.isEligibleSftpDownload(okDl0) && batchQ.isEligibleSftpDownload(okDl2M))
        precondition(!batchQ.isEligibleSftpUpload(okDl0))
        // Large files (> 2 MB) stay on single-file streaming
        let bigUp = Change(step: .copy, target: sftpA, source: localFile, size: sftpBatchMaxFileSize + 1)
        let bigDl = Change(step: .copy, target: localFile, source: sftpA, size: sftpBatchMaxFileSize + 1)
        precondition(!batchQ.isEligibleSftpUpload(bigUp) && !batchQ.isEligibleSftpDownload(bigDl))
        // Move, direct server-side copy, relay, glob, and overlong paths excluded
        precondition(!batchQ.isEligibleSftpUpload(Change(step: .move, target: sftpA, source: localFile, size: 10)))
        precondition(!batchQ.isEligibleSftpDownload(Change(step: .copy, target: sftpA, source: sftpA, size: 10)))
        precondition(!batchQ.isEligibleSftpDownload(Change(step: .copy, target: sftpB, source: sftpA, size: 10)))
        precondition(!batchQ.isEligibleSftpUpload(Change(step: .copy, target: sftpGlob, source: localFile, size: 10)))
        precondition(!batchQ.isEligibleSftpDownload(Change(step: .copy, target: localFile, source: sftpGlob, size: 10)))
        let longRemote = try Place.parse("sftp://box/" + String(repeating: "a", count: 1905))
        precondition(!batchQ.isEligibleSftpUpload(Change(step: .copy, target: longRemote, source: localFile, size: 10)))
        precondition(!batchQ.isEligibleSftpDownload(Change(step: .copy, target: localFile, source: longRemote, size: 10)))
        // Existing partial resume file excludes download from batching
        let partialDl = Change(step: .copy, target: localFile, source: sftpA, size: 1024)
        let partialFile = batchQDir.appendingPathComponent(partialDl.id.uuidString).appendingPathComponent("partial")
        try privateFolder(partialFile.deletingLastPathComponent())
        try Data("part".utf8).write(to: partialFile)
        precondition(!batchQ.isEligibleSftpDownload(partialDl))
        try? fm.removeItem(at: partialFile.deletingLastPathComponent())
        precondition(batchQ.isEligibleSftpDownload(partialDl))

        // S3 persistent session scoping, S3BatchItemResult decoding, and socket dir cleanup
        let s3A = try Place.parse("s3://bucket-a/dir", flags: ["--profile", "work", "--region", "us-east-1"])
        let s3AChild = try s3A.child("file.txt")
        var s3B = s3A
        s3B.root = "s3://bucket-b"
        var s3OtherRegion = s3A
        s3OtherRegion.flags = ["--profile", "work", "--region", "eu-west-1"]
        precondition(s3A.socket == s3AChild.socket && s3A.socket.count < 104)
        precondition(s3A.socket != s3B.socket && s3A.socket != s3OtherRegion.socket)

        let s3BatchRes = try JSONDecoder().decode(
            [S3BatchItemResult].self,
            from: Data(#"[{"ok":true,"etag":"\"abc\"","size":4096,"error":""},{"ok":false,"etag":"","size":0,"error":"Access denied"}]"#.utf8)
        )
        precondition(s3BatchRes.count == 2 && s3BatchRes[0].ok && s3BatchRes[0].etag == "\"abc\"" && s3BatchRes[0].size == 4096)
        precondition(!s3BatchRes[1].ok && s3BatchRes[1].error == "Access denied")

        let s3CleanupDir = root.appendingPathComponent("s3-cleanup-test")
        try privateFolder(s3CleanupDir)
        let fakeS3Sock = s3CleanupDir.appendingPathComponent("s3-0123456789abcdef.sock")
        let fakeS3Lock = s3CleanupDir.appendingPathComponent("s3-0123456789abcdef.sock.lock")
        let keepOther = s3CleanupDir.appendingPathComponent("keep.txt")
        try Data().write(to: fakeS3Sock)
        try Data().write(to: fakeS3Lock)
        try Data("ok".utf8).write(to: keepOther)
        closeS3SessionDir(s3CleanupDir)
        precondition(!fm.fileExists(atPath: fakeS3Sock.path))
        precondition(!fm.fileExists(atPath: fakeS3Lock.path))
        precondition(fm.fileExists(atPath: keepOther.path))
    }

    guard ProcessInfo.processInfo.environment["TF_TEST_SERVERS"] == "1" else { return }
    var checkout = binary.deletingLastPathComponent()
    if checkout
        .lastPathComponent ==
        "MacOS"
    {
        checkout = checkout.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }
    let base = checkout.appendingPathComponent(".dev/sftp")
    let known = base.appendingPathComponent("known_hosts")
    let port = try String(contentsOf: known, encoding: .utf8).split(separator: " ")[0].dropFirst(12)
    let ssh = try Place.parse(
        "sftp://dev@127.0.0.1:\(port)/~",
        flags: ["-i", base.appendingPathComponent("id_ed25519").path, "--known-hosts", known.path]
    ).child(root.lastPathComponent)
    let s3 = try Place.parse("s3://transfusion", flags: ["--rustfs"]).child(root.lastPathComponent)
    try ssh.makeFolder(); try s3.makeFolder()
    defer {
        for p in [ssh, s3] {
            if let entries = try? p.list() {
                for item in entries where !item.folder { try? p.child(item.name).remove(folder: false) }
            }
            try? p.remove(folder: true)
        }
    }
    let remote = try ssh.child("a file")
    try remote.write(from: first.url)
    try remote.run(["set-mode", remote.address, "640"])
    let listing = try ssh.list()
    precondition(listing.first { $0.name == remote.leaf }?.mode == "640")
    let sshDuplicate = try Plan.build(ssh, ssh, items: ssh.list(), mode: "Duplicate", name: "duplicate")
    try execute(sshDuplicate.approved(mirror: false))
    let sshRename = try Plan.build(ssh, ssh, items: ssh.list().filter { $0.name == "duplicate" }, mode: "Rename", name: "renamed")
    precondition(sshRename.changes.count == 1 && sshRename.changes[0].step == .move)
    try execute(sshRename.approved(mirror: false))
    let sshDelete = try Plan.build(ssh, ssh, items: ssh.list().filter { $0.name == "renamed" }, mode: "Delete")
    precondition(sshDelete.changes.count == 1 && sshDelete.changes[0].before?.hasPrefix("sftp:") == true)
    try execute(sshDelete.approved(mirror: false))
    let relay = try Plan.build(ssh, s3, items: ssh.list(), mode: "Copy")
    try execute(relay.approved(mirror: false))
    // Fresh large S3 download uses streaming aws s3 cp instead of per-chunk range calls.
    let freshS3Target = try local.child("fresh-s3-large")
    let bigData = Data(repeating: 66, count: chunk + 1024)
    try bigData.write(to: first.url)
    let bigFresh = try s3.child("large-fresh")
    try bigFresh.write(from: first.url)
    let s3FreshPlan = try Plan.build(s3, local, items: s3.list().filter { $0.name == "large-fresh" }, mode: "Copy", name: "fresh-s3-large")
    precondition(s3FreshPlan.changes.count == 1 && !(s3FreshPlan.changes[0].original?.isEmpty ?? true))
    try execute(s3FreshPlan.approved(mirror: false))
    let freshS3Data = try Data(contentsOf: freshS3Target.url)
    precondition(freshS3Data == bigData)
    let cloud = try s3.child("a file")
    let copy = try Plan.build(
        s3,
        s3,
        items: s3.list().filter { $0.name == "a file" },
        mode: "Duplicate",
        name: "copy"
    )
    try execute(copy.approved(mirror: false))
    var edit = try Edit.begin(cloud)
    defer { try? fm.removeItem(at: edit.url.deletingLastPathComponent()) }
    try Data("edited".utf8).write(to: edit.url)
    try edit.upload()
    try cloud.write(from: first.url)
    do { try edit.upload(); fatalError("overwrote newer edit") } catch {}
    let data = Data(repeating: 65, count: chunk + 512)
    try data.write(to: first.url)
    let big = try s3.child("large")
    try big.write(from: first.url)
    let c = try Change(step: .copy, target: extra, source: big, original: big.fingerprint(), size: data.count)
    let partial = dir.appendingPathComponent(c.id.uuidString).appendingPathComponent("partial")
    try privateFolder(partial.deletingLastPathComponent())
    try data.prefix(chunk).write(to: partial)
    try JSONEncoder().encode(Checkpoint(pending: [c], partial: [c.id.uuidString: digest(partial)]))
        .write(to: dir.appendingPathComponent("queue.json"))
    try QueueModel(dir).execute()
    let result = try Data(contentsOf: extra.url)
    precondition(result == data)

    // Batched small-file S3 upload & download + single-file stale conflict isolation against RustFS
    let batchLocalUp = try local.child("s3-batch-up")
    let batchLocalDown = try local.child("s3-batch-down")
    try batchLocalUp.makeFolder()
    try batchLocalDown.makeFolder()
    let batchRemote = try s3.child("batch-small")
    try batchRemote.makeFolder()
    defer {
        if let entries = try? batchRemote.list() {
            for item in entries where !item.folder { try? batchRemote.child(item.name).remove(folder: false) }
        }
        try? batchRemote.remove(folder: true)
        s3.closeSession()
    }
    for i in 0 ..< 12 {
        try Data(String(format: "payload-%02d", i).utf8).write(to: batchLocalUp.child(String(format: "f%02d.txt", i)).url)
    }
    let upPlan = try Plan.build(batchLocalUp, batchRemote, items: batchLocalUp.list(), mode: "Copy")
    precondition(upPlan.changes.count == 12)
    try execute(upPlan.approved(mirror: false))
    let remoteListed = try batchRemote.list()
    precondition(remoteListed.count == 12)
    let downPlan = try Plan.build(batchRemote, batchLocalDown, items: remoteListed, mode: "Copy")
    precondition(downPlan.changes.count == 12)
    // Concurrently modify 1 remote file after planning -> ONLY that 1 file fails stale check, other 11 download cleanly!
    let modifiedFile = try local.child("modified-remote.txt")
    try Data("modified-after-plan".utf8).write(to: modifiedFile.url)
    try batchRemote.child("f05.txt").write(from: modifiedFile.url)
    do {
        try execute(downPlan.approved(mirror: false))
        fatalError("Expected stale source conflict on f05.txt")
    } catch {
        precondition(error.localizedDescription.contains("Source changed"))
    }
    let f05Path = try batchLocalDown.child("f05.txt").path
    precondition(!fm.fileExists(atPath: f05Path))
    for i in 0 ..< 12 where i != 5 {
        let p = try batchLocalDown.child(String(format: "f%02d.txt", i)).url
        let got = try Data(contentsOf: p)
        precondition(got == Data(String(format: "payload-%02d", i).utf8))
    }
}
