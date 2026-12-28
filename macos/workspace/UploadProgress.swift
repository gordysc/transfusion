import Darwin
import Foundation

/// Measures how much of a local file an upload has read so far.
///
/// The upload tools (sftp, aws, rclone and the Python helper) do not share a way to report
/// progress, and sftp only reports it to a terminal. All of them read the source file from start to
/// end, so the kernel's read position in that file shows how far the upload is. Tools that read
/// ahead or send several parts at once are slightly behind this number.
struct UploadProbe {
    /// The volume that holds the source file. Together with `inode` it identifies the file,
    /// even when a tool opens it through a different path.
    private let device: UInt32
    /// The file's number on that volume.
    private let inode: UInt64
    /// The process that Transfusion launched. The upload tool is this process or a descendant of it.
    private let root: pid_t

    /// Prepares to watch one upload.
    ///
    /// The initializer is failable (`init?`): it returns `nil` when the file cannot be inspected, so
    /// a missing measurement never stops the upload itself.
    /// - Parameters:
    ///   - file: The local file being uploaded.
    ///   - process: The running command that uploads it.
    init?(file: URL, process: Process) {
        var info = stat()
        // `&info` passes a pointer, so the C function can fill in the struct. This calls `lstat`
        // because Swift takes `Darwin.stat(…)` for the struct. They differ only for symbolic links,
        // which are never uploaded.
        guard Darwin.lstat(file.path, &info) == 0 else { return nil }
        // `stat` has a signed device number and the process API an unsigned one.
        // `bitPattern` keeps the bits as they are, where a plain conversion crashes on a negative.
        device = UInt32(bitPattern: info.st_dev)
        inode = info.st_ino
        root = process.processIdentifier
    }

    /// Finds the furthest position that any process of the upload has reached in the file.
    /// - Returns: The number of bytes read, or `nil` when no process has the file open.
    func bytesRead() -> Int? {
        var furthest: Int?
        var waiting = [root]
        // Walk the process tree, because `transfusion` starts the real tool as a child.
        while let pid = waiting.popLast() {
            waiting += Self.children(of: pid)
            for offset in offsets(in: pid) { furthest = max(furthest ?? 0, offset) }
        }
        return furthest
    }

    /// Lists the direct children of a process.
    /// - Parameter pid: The parent process.
    /// - Returns: The child process IDs, or an empty array when the process has ended.
    private static func children(of pid: pid_t) -> [pid_t] {
        // Unused slots stay 0, which is never a child, so the filter removes them.
        var pids = [pid_t](repeating: 0, count: 64)
        // `MemoryLayout.stride` is the space that one element takes up in an array.
        let size = Int32(pids.count * MemoryLayout<pid_t>.stride)
        guard proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(pid), &pids, size) > 0 else { return [] }
        return pids.filter { $0 > 0 }
    }

    /// Reads the position of every handle that a process has open on the source file.
    /// - Parameter pid: The process to inspect.
    /// - Returns: One position per open handle. Empty when the process does not have the file open.
    private func offsets(in pid: pid_t) -> [Int] {
        var handles = [proc_fdinfo](repeating: proc_fdinfo(), count: 256)
        let stride = MemoryLayout<proc_fdinfo>.stride
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &handles, Int32(handles.count * stride))
        guard used > 0 else { return [] }
        // `compactMap` drops every handle for which the closure returns `nil`.
        return handles.prefix(Int(used) / stride).compactMap { handle in
            // Skip sockets and pipes. Only a vnode handle refers to a file.
            guard handle.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) else { return nil }
            var info = vnode_fdinfo()
            let size = Int32(MemoryLayout<vnode_fdinfo>.size)
            guard proc_pidfdinfo(pid, handle.proc_fd, PROC_PIDFDVNODEINFO, &info, size) == size,
                  info.pvi.vi_stat.vst_dev == device, info.pvi.vi_stat.vst_ino == inode
            else { return nil }
            return Int(info.pfi.fi_offset)
        }
    }

    /// Reports the position four times a second until the caller stops it.
    /// - Parameter report: Receives the number of bytes read. It runs on a background queue.
    /// - Returns: A closure that stops the reports. No report arrives after it returns.
    func watch(_ report: @escaping (Int) -> Void) -> () -> Void {
        let queue = DispatchQueue(label: "transfusion.upload-progress", qos: .utility)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
        // The closure keeps `furthest` alive between ticks. The bar must not move back when a tool
        // rereads a part to compute its checksum.
        var furthest = 0
        timer.setEventHandler {
            guard let bytes = bytesRead(), bytes > furthest else { return }
            furthest = bytes
            report(bytes)
        }
        timer.resume()
        return {
            timer.cancel()
            // `cancel` does not wait for a tick that has already started. The queue runs one block at
            // a time, so an empty `sync` block returns only after that tick ends. Without it, a late
            // report could bring back the bar of a finished transfer.
            queue.sync {}
        }
    }
}
