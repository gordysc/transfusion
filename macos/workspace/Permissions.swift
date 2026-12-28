import SwiftUI

struct PermissionSheet: View {
    @ObservedObject var pane: PaneModel
    @Environment(\.dismiss) var dismiss
    @State private var changes = [Int: Bool]()
    @State private var mode = ""
    @State private var running = false
    @State private var error = ""
    @State private var files: [Item]
    let parent: Place

    init(pane: PaneModel) {
        self.pane = pane
        parent = pane.place
        _files = State(initialValue: pane.selected.filter { $0.editable })
    }

    func proposed(_ file: Item) -> String {
        var bits = Int(mode.isEmpty ? file.mode ?? "" : mode, radix: 8) ?? 0
        for (mask, enabled) in changes { bits = enabled ? bits | mask : bits & ~mask }
        return String(format: "%03o", bits)
    }

    var updates: [Item] { files.filter { proposed($0) != $0.mode } }
    var valid: Bool { mode.isEmpty || (mode.count == 3 && mode.allSatisfy { "01234567".contains($0) }) }

    func apply() {
        let batch = updates.map { ($0, proposed($0)) }
        running = true
        DispatchQueue.global().async {
            var failures = [Item]()
            var message = ""
            for (item, value) in batch {
                do {
                    let file = try parent.child(item.name)
                    try file.run(["set-mode", file.address, value])
                } catch { failures.append(item); message = error.localizedDescription }
            }
            let failed = failures, reason = message
            DispatchQueue.main.async {
                running = false
                if pane.place == parent { pane.load(parent) }
                if failed.isEmpty { dismiss() }
                else { files = failed; error = reason }
            }
        }
    }

    var body: some View {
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
                            let count = files.filter { (Int(proposed($0), radix: 8) ?? 0) & mask != 0 }.count
                            let checked = count > 0 && count == files.count
                            Button {
                                if changes[mask] == false { changes[mask] = nil }
                                else { changes[mask] = count != files.count }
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
            List(files) { file in
                HStack {
                    Text(file.name).lineLimit(1)
                    Spacer()
                    Text((file.mode ?? "") + " → " + (valid ? proposed(file) : "—")).monospaced()
                }
            }.frame(height: 140)
            if !error.isEmpty { Text(error).foregroundStyle(red) }
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }
                Spacer()
                Button("Apply to \(updates.count) files") { apply() }.disabled(!valid || updates.isEmpty)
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
