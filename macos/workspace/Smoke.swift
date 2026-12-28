import Combine
import Foundation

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
    }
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
          try destination.child("nested").child("two").fingerprint() == second.child("two").fingerprint()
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
    try execute(renamed.approved(mirror: false))
    precondition(!fm.fileExists(atPath: second.path))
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
    let sourceHash = try first.fingerprint()
    let groupA = try b.child("group A"), groupB = try b.child("group B")
    try scheduler.start([Change(step: .copy, target: groupA, source: first, original: sourceHash)])
    do {
        try scheduler.start([Change(step: .copy, target: groupB, source: first, original: sourceHash)])
    } catch {
        while scheduler.running { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        try scheduler.start([Change(step: .copy, target: groupB, source: first, original: sourceHash)])
    }
    let deadline = Date().addingTimeInterval(10)
    while scheduler.running, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    guard !scheduler.running, !scheduler.paused, try groupA.fingerprint() == sourceHash,
          try groupB.fingerprint() == sourceHash else { throw Problem("Queue did not finish both groups") }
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
    let subscription = resumed.$progress.compactMap { $0[largeCopy.id] }.sink { samples.append($0) }
    resumed.resume()
    let timeout = Date().addingTimeInterval(10)
    while resumed.running, Date() < timeout { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    subscription.cancel()
    guard !resumed.running, resumed.progress.isEmpty, resumed.labels[largeCopy.id] == "Done",
          try Data(contentsOf: output.url) == payload,
          var sample = samples.first(where: { $0.bytes != nil }), sample.bytes == chunk,
          samples.contains(where: { $0.bytes == payload.count })
    else { throw Problem("Missing progress for recovered copy") }
    sample.bytes = chunk + 256
    precondition(sample.timing(total: payload.count, elapsed: .seconds(2)).hasSuffix("2s left"))
    precondition(TransferProgress("Uploading").fraction(total: payload.count) == nil)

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
    let relay = try Plan.build(ssh, s3, items: ssh.list(), mode: "Copy")
    try execute(relay.approved(mirror: false))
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
}
