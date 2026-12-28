import SwiftUI

struct PermissionTarget: Identifiable {
    let item: Item
    let baseBits: Int
    var id: String { item.id }

    init(_ item: Item) {
        self.item = item
        self.baseBits = Int(item.mode ?? "", radix: 8) ?? 0
    }
}

struct PermissionSummary {
    let overrideBits: Int?
    let setMask: Int
    let clearMask: Int
    let updateCount: Int
    private let c0, c1, c2, c3, c4, c5, c6, c7, c8: Int

    func bitCount(row: Int, column: Int) -> Int {
        switch row * 3 + column {
        case 0: c0
        case 1: c1
        case 2: c2
        case 3: c3
        case 4: c4
        case 5: c5
        case 6: c6
        case 7: c7
        default: c8
        }
    }

    static func compute(targets: [PermissionTarget], mode: String, changes: [Int: Bool]) -> PermissionSummary {
        var setMask = 0
        var clearMask = 0
        for (mask, enabled) in changes {
            if enabled { setMask |= mask }
            else { clearMask |= mask }
        }
        let overrideBits: Int? = mode.isEmpty ? nil : (Int(mode, radix: 8) ?? 0)
        var c0 = 0, c1 = 0, c2 = 0, c3 = 0, c4 = 0, c5 = 0, c6 = 0, c7 = 0, c8 = 0
        var updates = 0
        if let fixed = overrideBits {
            let p = (fixed | setMask) & ~clearMask
            let n = targets.count
            for t in targets where t.baseBits != p { updates += 1 }
            c0 = (p & 0o400) != 0 ? n : 0
            c1 = (p & 0o200) != 0 ? n : 0
            c2 = (p & 0o100) != 0 ? n : 0
            c3 = (p & 0o040) != 0 ? n : 0
            c4 = (p & 0o020) != 0 ? n : 0
            c5 = (p & 0o010) != 0 ? n : 0
            c6 = (p & 0o004) != 0 ? n : 0
            c7 = (p & 0o002) != 0 ? n : 0
            c8 = (p & 0o001) != 0 ? n : 0
        } else {
            let keepMask = ~clearMask
            for t in targets {
                let p = (t.baseBits | setMask) & keepMask
                if p != t.baseBits { updates += 1 }
                c0 += (p >> 8) & 1
                c1 += (p >> 7) & 1
                c2 += (p >> 6) & 1
                c3 += (p >> 5) & 1
                c4 += (p >> 4) & 1
                c5 += (p >> 3) & 1
                c6 += (p >> 2) & 1
                c7 += (p >> 1) & 1
                c8 += p & 1
            }
        }
        return PermissionSummary(
            overrideBits: overrideBits,
            setMask: setMask,
            clearMask: clearMask,
            updateCount: updates,
            c0: c0, c1: c1, c2: c2, c3: c3, c4: c4, c5: c5, c6: c6, c7: c7, c8: c8
        )
    }
}

func formatOctal3(_ bits: Int) -> String {
    let d0 = UInt8(48 + ((bits >> 6) & 7))
    let d1 = UInt8(48 + ((bits >> 3) & 7))
    let d2 = UInt8(48 + (bits & 7))
    return String(decoding: [d0, d1, d2], as: UTF8.self)
}

private struct PermissionRowView: View, Equatable {
    let name: String
    let currentMode: String
    let baseBits: Int
    let overrideBits: Int?
    let setMask: Int
    let clearMask: Int
    let valid: Bool

    var body: some View {
        let proposedBits = ((overrideBits ?? baseBits) | setMask) & ~clearMask
        HStack {
            Text(name).lineLimit(1)
            Spacer()
            Text(currentMode + " → " + (valid ? formatOctal3(proposedBits) : "—")).monospaced()
        }
    }
}

struct PermissionSheet: View {
    let pane: PaneModel
    @Environment(\.dismiss) var dismiss
    @State private var changes = [Int: Bool]()
    @State private var mode = ""
    @State private var running = false
    @State private var error = ""
    @State private var targets: [PermissionTarget]
    let parent: Place

    init(pane: PaneModel) {
        self.pane = pane
        parent = pane.place
        _targets = State(initialValue: pane.selected.compactMap { $0.editable ? PermissionTarget($0) : nil })
    }

    var valid: Bool { mode.isEmpty || (mode.count == 3 && mode.allSatisfy { "01234567".contains($0) }) }

    func apply(summary: PermissionSummary) {
        let keepMask = ~summary.clearMask
        var batch = [(PermissionTarget, String)]()
        batch.reserveCapacity(summary.updateCount)
        for target in targets {
            let p = ((summary.overrideBits ?? target.baseBits) | summary.setMask) & keepMask
            if p != target.baseBits { batch.append((target, formatOctal3(p))) }
        }
        running = true
        DispatchQueue.global().async {
            var failures = [PermissionTarget]()
            var message = ""
            if parent.sftp, batch.count > 1 {
                do {
                    let ops: [[String: Any]] = try batch.map { target, value in
                        let file = try parent.child(target.item.name)
                        return ["op": "set-mode", "remote": file.address, "mode": value]
                    }
                    let results = try parent.runSftpBatch(ops)
                    for (idx, err) in results.enumerated() where !err.isEmpty {
                        failures.append(batch[idx].0)
                        if message.isEmpty { message = err }
                    }
                } catch {
                    failures = batch.map(\.0)
                    message = error.localizedDescription
                }
            } else {
                for (target, value) in batch {
                    do {
                        let file = try parent.child(target.item.name)
                        try file.run(["set-mode", file.address, value])
                    } catch { failures.append(target); message = error.localizedDescription }
                }
            }
            let failed = failures, reason = message
            DispatchQueue.main.async {
                running = false
                if pane.place == parent { pane.load(parent) }
                if failed.isEmpty { dismiss() }
                else { targets = failed; error = reason }
            }
        }
    }

    var body: some View {
        let summary = PermissionSummary.compute(targets: targets, mode: mode, changes: changes)
        let total = targets.count
        let isValid = valid
        VStack(alignment: .leading, spacing: 12) {
            Text("SFTP permissions").font(.title2.bold())
            TextField("Three octal digits or leave blank to keep existing modes", text: $mode)
                .onChange(of: mode) { changes = [:] }
            Grid(alignment: .leading) {
                ForEach(0..<3) { row in
                    GridRow {
                        Text(["Owner", "Group", "Others"][row])
                        ForEach(0..<3) { column in
                            let mask = 1 << (8 - row * 3 - column)
                            let count = summary.bitCount(row: row, column: column)
                            let checked = count > 0 && count == total
                            Button {
                                if changes[mask] == false { changes[mask] = nil }
                                else { changes[mask] = count != total }
                            } label: {
                                Label(["Read", "Write", "Execute"][column], systemImage:
                                    count == 0 ? "square" : checked ? "checkmark.square.fill" : "minus.square.fill")
                                    .foregroundStyle(checked ? Color.black : .primary)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(checked ? red : .gray.opacity(0.25))
                        }
                    }
                }
            }
            List(targets) { target in
                PermissionRowView(
                    name: target.item.name,
                    currentMode: target.item.mode ?? "",
                    baseBits: target.baseBits,
                    overrideBits: summary.overrideBits,
                    setMask: summary.setMask,
                    clearMask: summary.clearMask,
                    valid: isValid
                ).equatable()
            }.frame(height: 140)
            if !error.isEmpty { Text(error).foregroundStyle(red) }
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }
                Spacer()
                Button("Apply to \(summary.updateCount) files") { apply(summary: summary) }
                    .disabled(!isValid || summary.updateCount == 0)
            }
        }.padding(20).frame(width: 480).disabled(running).interactiveDismissDisabled(running)
    }
}

extension Item {
    var editable: Bool {
        guard !folder, !link, let mode else { return false }
        return mode.count == 3 && mode.allSatisfy { "01234567".contains($0) }
    }
}
