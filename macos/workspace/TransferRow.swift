import SwiftUI

struct TransferProgress {
    let phase: String
    let started = ContinuousClock.now
    let baseline: Int
    var bytes: Int?
    var stopped: String?

    init(_ phase: String, offset: Int? = nil) {
        self.phase = phase
        baseline = offset ?? 0
        bytes = offset
    }

    func fraction(total: Int) -> Double? {
        guard let bytes, total > 0 else { return nil }
        return min(1, Double(bytes) / Double(total))
    }

    func timing(total: Int, elapsed: Duration) -> String {
        guard stopped == nil else { return "" }
        let seconds = elapsed / .seconds(1)
        guard let bytes, bytes > baseline, bytes < total, seconds >= 1 else {
            return Self.duration(Int(seconds)) + " elapsed"
        }
        let rate = Double(bytes - baseline) / seconds
        let remaining = Int(ceil(Double(total - bytes) / rate))
        return Self.size(Int(rate)) + "/s · " + Self.duration(remaining) + " left"
    }

    static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private static func duration(_ seconds: Int) -> String {
        if seconds >= 3600 { return "\(seconds / 3600)h \(seconds / 60 % 60)m" }
        if seconds >= 60 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds)s"
    }
}

struct TransferRow: View {
    let row: TransferRowState
    let queue: QueueModel

    var body: some View {
        let change = row.change
        if let progress = row.progress {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(change.target.leaf).fontWeight(.medium).layoutPriority(1)
                    Text("→ " + change.target.parent.address).foregroundStyle(.secondary)
                    Spacer()
                    if let fraction = progress.fraction(total: change.size) {
                        Text("\(Int(fraction * 100))%").bold().fixedSize()
                    }
                }.truncationMode(.middle).help(change.target.address)
                // With a `nil` value the bar is animated instead of filled. Steps that cannot be
                // measured, such as a server copy, still show a bar and the row keeps its height.
                ProgressView(value: progress.fraction(total: change.size)).progressViewStyle(.linear)
                    .accessibilityLabel(progress.phase)
                HStack {
                    Text(progress.stopped ?? progress.phase).fontWeight(.medium)
                    if change.size > 0 {
                        Text((progress.bytes.map { TransferProgress.size($0) + " of " } ?? "")
                             + TransferProgress.size(change.size))
                    }
                    Spacer()
                    if progress.stopped == nil {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            Text(progress.timing(total: change.size, elapsed: progress.started.duration(to: .now)))
                        }
                    }
                }.foregroundStyle(.secondary).font(.callout)
            }.monospacedDigit().lineLimit(1).padding(.vertical, 3)
        } else {
            HStack {
                Text(change.step.rawValue)
                Text(change.target.address).lineLimit(1).truncationMode(.middle)
                Spacer()
                Text(row.label ?? (queue.paused ? "Paused" : "Waiting")).foregroundStyle(.secondary)
            }
        }
    }
}
