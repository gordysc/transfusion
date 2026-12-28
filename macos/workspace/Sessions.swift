import Foundation

/// Serialize password prompts and initial ControlMaster setup without blocking active transfers.
private let loginLock = NSLock()
// Access only under loginLock. Only cache classic credentials for the current session.
private var passwords = [UUID: Data]()
private var classicSessionDirs = Set<URL>()
private var s3SessionDirs = Set<URL>()

private func sendUnixShutdown(_ socketPath: String, payload: String) {
    var addr = sockaddr_un()
    let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
    let bytes = Array(socketPath.utf8)
    guard bytes.count < maxLen else { return }
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return }
    defer { Darwin.close(fd) }
    var noSigPipe: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    var tv = timeval(tv_sec: 1, tv_usec: 0)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    addr.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        for (i, b) in bytes.enumerated() { raw[i] = b }
        raw[bytes.count] = 0
    }
    let connected = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard connected == 0 else { return }
    let body = Array(payload.utf8)
    var n = UInt32(body.count).bigEndian
    var frame = withUnsafeBytes(of: &n) { Array($0) }
    frame.append(contentsOf: body)
    _ = frame.withUnsafeBytes { raw in Darwin.send(fd, raw.baseAddress!, raw.count, 0) }
    var reply = [UInt8](repeating: 0, count: 64)
    _ = Darwin.recv(fd, &reply, reply.count, 0)
}

private func sendClassicShutdown(_ socketPath: String) {
    sendUnixShutdown(socketPath, payload: "{\"op\":\"shutdown\"}")
}

private func sendS3Shutdown(_ socketPath: String) {
    sendUnixShutdown(socketPath, payload: "{\"kind\":\"shutdown\"}")
}

func closeClassicSessionDir(_ dir: URL) {
    if let names = try? fm.contentsOfDirectory(atPath: dir.path) {
        for name in names where name.hasPrefix("c-") {
            let path = dir.appendingPathComponent(name).path
            if name.hasSuffix(".sock") {
                sendClassicShutdown(path)
                Darwin.unlink(path)
            } else if name.hasSuffix(".sock.lock") {
                Darwin.unlink(path)
            }
        }
    }
    _ = Darwin.rmdir(dir.path)
}

func closeS3SessionDir(_ dir: URL) {
    if let names = try? fm.contentsOfDirectory(atPath: dir.path) {
        for name in names where name.hasPrefix("s3-") {
            let path = dir.appendingPathComponent(name).path
            if name.hasSuffix(".sock") {
                sendS3Shutdown(path)
                Darwin.unlink(path)
            } else if name.hasSuffix(".sock.lock") {
                Darwin.unlink(path)
            }
        }
    }
    _ = Darwin.rmdir(dir.path)
}

func closeAllClassicSessions() {
    let dirs = loginLock.withLock { () -> [URL] in
        passwords.removeAll()
        let all = Array(classicSessionDirs)
        classicSessionDirs.removeAll()
        return all
    }
    for dir in dirs { closeClassicSessionDir(dir) }
}

func closeAllS3Sessions() {
    let dirs = loginLock.withLock { () -> [URL] in
        let all = Array(s3SessionDirs)
        s3SessionDirs.removeAll()
        return all
    }
    for dir in dirs { closeS3SessionDir(dir) }
}

private func prompt(_ server: String, account: String?) throws -> Data {
    let task = Process(), pipe = Pipe()
    let dir = binary.deletingLastPathComponent()
    task.executableURL = dir.appendingPathComponent(dir.lastPathComponent == "MacOS" ? "../Resources/askpass" : "macos/askpass")
    let warning = server.hasPrefix("ftp:") || server.hasPrefix("http:") ? "Unencrypted connection. " : ""
    task.arguments = [warning + "Password for " + server]
    var env = ProcessInfo.processInfo.environment
    env["TF_SAVED_SERVER"] = account
    task.environment = env
    task.standardOutput = pipe
    try task.run()
    var answer = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    guard task.terminationStatus == 0 else { throw Problem("Sign-in cancelled.") }
    if answer.last == 10 { answer.removeLast() }
    return answer
}

/// Runs the `transfusion` command for a place and manages the connection that its commands share.
///
/// These methods are here and not in `Place.swift` because `private` at file level means "this file
/// only". That keeps the cached passwords out of reach of the rest of the app.
extension Place {
    func closeSession() {
        let dir = URL(fileURLWithPath: socket).deletingLastPathComponent()
        let (shouldCloseClassic, shouldCloseS3) = loginLock.withLock { () -> (Bool, Bool) in
            passwords[session] = nil
            return (classicSessionDirs.remove(dir) != nil, s3SessionDirs.remove(dir) != nil)
        }
        if shouldCloseClassic || classic {
            closeClassicSessionDir(dir)
        }
        if shouldCloseS3 || s3 {
            closeS3SessionDir(dir)
        }
    }

    private func runProcess(
        _ args: [String],
        separateStderr: Bool,
        register: ((Process) -> Void)?
    ) throws -> (Int32, Data, Data) {
        let password = flags.contains("--password")
        let sftp = root.hasPrefix("sftp://")
        let isClassic = classic
        var holdingLoginLock = false
        if sftp && !fm.fileExists(atPath: socket) {
            loginLock.lock()
            if fm.fileExists(atPath: socket) {
                loginLock.unlock()
            } else {
                holdingLoginLock = true
            }
        }
        defer { if holdingLoginLock { loginLock.unlock() } }
        var secret: Data?
        if password && !sftp {
            secret = try loginLock.withLock {
                if let cached = passwords[session] { return cached }
                let entered = try prompt(root, account: passwordAccount)
                passwords[session] = entered
                return entered
            }
        }
        let process = Process(), outPipe = Pipe()
        let errPipe = separateStderr ? Pipe() : outPipe
        process.executableURL = binary
        process.arguments = flags + args
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outPipe
        process.standardError = errPipe
        var input: Pipe?
        if secret != nil {
            input = Pipe()
            process.standardInput = input
            var env = ProcessInfo.processInfo.environment
            env["TF_CLASSIC_STDIN"] = "1"
            if isClassic {
                let dir = URL(fileURLWithPath: socket).deletingLastPathComponent()
                try loginLock.withLock {
                    try privateFolder(dir)
                    classicSessionDirs.insert(dir)
                }
                env["TF_WORKSPACE_SOCKET"] = socket
            }
            process.environment = env
        } else if sftp || isClassic || s3 {
            let dir = URL(fileURLWithPath: socket).deletingLastPathComponent()
            if holdingLoginLock { try privateFolder(dir) }
            else {
                try loginLock.withLock {
                    try privateFolder(dir)
                    if isClassic { classicSessionDirs.insert(dir) }
                    if s3 { s3SessionDirs.insert(dir) }
                }
            }
            var env = ProcessInfo.processInfo.environment
            if sftp && password { env["TF_SAVED_SERVER"] = passwordAccount }
            env["TF_WORKSPACE_SOCKET"] = socket
            process.environment = env
        }
        try process.run()
        register?(process)
        if let input, let secret {
            try input.fileHandleForWriting.write(contentsOf: secret)
            try input.fileHandleForWriting.close()
        }
        var errData = Data()
        let errGroup = DispatchGroup()
        if separateStderr {
            errGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                errGroup.leave()
            }
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        if separateStderr { errGroup.wait() }
        process.waitUntilExit()
        if let secret, process.terminationStatus != 0 {
            loginLock.withLock {
                if passwords[session] == secret { passwords[session] = nil }
            }
        }
        return (process.terminationStatus, outData, errData)
    }

    @discardableResult func run(_ args: [String], register: ((Process) -> Void)? = nil) throws -> Data {
        let (status, outData, errData) = try runProcess(args, separateStderr: true, register: register)
        guard status == 0 else {
            let errText = String(decoding: errData, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let outText = String(decoding: outData, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            throw Problem(errText.isEmpty ? outText : errText)
        }
        return outData
    }

    func runBatch(_ args: [String], register: ((Process) -> Void)? = nil) throws -> BatchReport {
        let (status, outData, errData) = try runProcess(args, separateStderr: true, register: register)
        if status == 0 {
            if !outData.isEmpty, let report = try? JSONDecoder().decode(BatchReport.self, from: outData) {
                return report
            }
            return BatchReport(completed: 0, failures: [])
        }
        if status == 1, !outData.isEmpty, let report = try? JSONDecoder().decode(BatchReport.self, from: outData) {
            return report
        }
        let errText = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let outText = String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        throw Problem(errText.isEmpty ? outText : errText)
    }

    func versionsBatch(_ places: [Place], register: ((Process) -> Void)? = nil) throws -> [BatchVersion] {
        guard !places.isEmpty else { return [] }
        let (status, outData, errData) = try runProcess(
            ["version-of"] + places.map(\.address),
            separateStderr: true,
            register: register
        )
        guard status == 0 else {
            let errText = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let outText = String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Problem(errText.isEmpty ? outText : errText)
        }
        let decoded = try JSONDecoder().decode([BatchVersion].self, from: outData)
        guard decoded.count == places.count else {
            throw Problem("Incomplete batch version response.")
        }
        return decoded
    }

    func runSftpBatch(_ ops: [[String: Any]], register: ((Process) -> Void)? = nil) throws -> [String] {
        guard sftp, !ops.isEmpty else { return [] }
        let password = flags.contains("--password")
        var holdingLoginLock = false
        if !fm.fileExists(atPath: socket) {
            loginLock.lock()
            if fm.fileExists(atPath: socket) {
                loginLock.unlock()
            } else {
                holdingLoginLock = true
            }
        }
        defer { if holdingLoginLock { loginLock.unlock() } }
        let dir = URL(fileURLWithPath: socket).deletingLastPathComponent()
        if holdingLoginLock { try privateFolder(dir) }
        else { try loginLock.withLock { try privateFolder(dir) } }
        var payload = Data()
        for op in ops {
            payload.append(try JSONSerialization.data(withJSONObject: op))
            payload.append(0x0A)
        }
        let process = Process(), outPipe = Pipe(), errPipe = Pipe(), inPipe = Pipe()
        process.executableURL = binary
        process.arguments = flags + ["sftp-batch", root]
        var env = ProcessInfo.processInfo.environment
        if password { env["TF_SAVED_SERVER"] = passwordAccount }
        env["TF_WORKSPACE_SOCKET"] = socket
        process.environment = env
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()
        register?(process)
        try inPipe.fileHandleForWriting.write(contentsOf: payload)
        try inPipe.fileHandleForWriting.close()
        var errData = Data()
        let errGroup = DispatchGroup()
        errGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            errGroup.leave()
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        errGroup.wait()
        process.waitUntilExit()
        if let decoded = try? JSONDecoder().decode([String].self, from: outData), decoded.count == ops.count {
            return decoded
        }
        let msg = String(decoding: errData.isEmpty ? outData : errData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        throw Problem(msg.isEmpty ? "SFTP batch operation failed" : msg)
    }

    func runS3Batch(_ ops: [[String: Any]], register: ((Process) -> Void)? = nil) throws -> [S3BatchItemResult] {
        guard s3, !ops.isEmpty else { return [] }
        let dir = URL(fileURLWithPath: socket).deletingLastPathComponent()
        try loginLock.withLock {
            try privateFolder(dir)
            s3SessionDirs.insert(dir)
        }
        var payload = Data()
        for op in ops {
            payload.append(try JSONSerialization.data(withJSONObject: op))
            payload.append(0x0A)
        }
        let process = Process(), outPipe = Pipe(), errPipe = Pipe(), inPipe = Pipe()
        process.executableURL = binary
        process.arguments = flags + ["s3-batch", root]
        var env = ProcessInfo.processInfo.environment
        env["TF_WORKSPACE_SOCKET"] = socket
        process.environment = env
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()
        register?(process)
        try inPipe.fileHandleForWriting.write(contentsOf: payload)
        try inPipe.fileHandleForWriting.close()
        var errData = Data()
        let errGroup = DispatchGroup()
        errGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            errGroup.leave()
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        errGroup.wait()
        process.waitUntilExit()
        if let decoded = try? JSONDecoder().decode([S3BatchItemResult].self, from: outData), decoded.count == ops.count {
            return decoded
        }
        let msg = String(decoding: errData.isEmpty ? outData : errData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        throw Problem(msg.isEmpty ? "S3 batch operation failed" : msg)
    }
}
