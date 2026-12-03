import Foundation
import Darwin

/// Result of a completed subprocess run.
struct ExecOutcome: Equatable {
    let exitCode: Int32
    let stdout: String
    let stderr: String

    var succeeded: Bool { exitCode == 0 }
}

enum ShellError: Error, LocalizedError, Equatable {
    case launchFailed(path: String, reason: String)
    case timedOut(program: String)

    var errorDescription: String? {
        switch self {
        case .launchFailed(let path, let reason):
            return "Could not run \(path): \(reason)"
        case .timedOut(let program):
            return "\(program) timed out"
        }
    }
}

/// Thread-safe process-exit waiter. Supports multiple concurrent waiters
/// and remains usable after the first exit (unlike Process.terminationHandler).
final class ProcessWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var exited = false
    private var status: Int32 = 0
    private var waiters: [CheckedContinuation<Int32, Never>] = []
    private var handlerInstalled = false
    private var process: Process?

    func attach(_ process: Process) {
        lock.lock()
        guard !handlerInstalled else {
            lock.unlock()
            return
        }
        handlerInstalled = true
        self.process = process
        lock.unlock()

        // Install the handler FIRST: if the process exits between run() and
        // attach(), setting the handler on a terminated process invokes it
        // immediately. The isRunning check below only covers the window
        // before the handler takes effect.
        process.terminationHandler = { [weak self] finished in
            self?.finish(finished.terminationStatus)
        }
        if !process.isRunning {
            finish(process.terminationStatus)
        }
    }

    private func finish(_ status: Int32) {
        lock.lock()
        defer { lock.unlock() }
        guard !exited else { return }
        exited = true
        self.status = status
        let resumees = waiters
        waiters = []
        resumees.forEach { $0.resume(returning: status) }
    }

    private func currentStatusIfExited() -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        return exited ? status : nil
    }

    /// Suspends until the process exits; returns its exit status.
    func exitStatus() async -> Int32 {
        if let st = currentStatusIfExited() {
            return st
        }

        return await withCheckedContinuation { (cont: CheckedContinuation<Int32, Never>) in
            lock.lock()
            defer { lock.unlock() }
            if exited {
                cont.resume(returning: status)
            } else {
                waiters.append(cont)
            }
        }
    }
}

/// Reads a process pipe without ever blocking the caller: accumulates raw
/// bytes and (optionally) emits complete lines on the reader queue.
/// Line splitting is done on bytes so multi-byte UTF-8 never splits a line
/// mid-character.
final class PipeAccumulator: @unchecked Sendable {
    let pipe = Pipe()
    private let lock = NSLock()
    private var data = Data()
    private var pending = Data()
    private let lineHandler: (@Sendable (String) -> Void)?

    init(lineHandler: (@Sendable (String) -> Void)? = nil) {
        self.lineHandler = lineHandler
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self else { return }
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                self.flushPendingLine()
                return
            }
            self.consume(chunk)
        }
    }

    private func consume(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        var lines: [String] = []
        if lineHandler != nil {
            pending.append(chunk)
            while let nl = pending.firstIndex(of: 0x0A) {
                var lineData = pending[pending.startIndex..<nl]
                if lineData.last == 0x0D { lineData = lineData.dropLast() }
                lines.append(String(decoding: lineData, as: UTF8.self))
                pending.removeSubrange(pending.startIndex...nl)
            }
        }
        lock.unlock()
        lines.forEach { lineHandler?($0) }
    }

    private func flushPendingLine() {
        lock.lock()
        let rest = pending
        pending = Data()
        lock.unlock()
        if !rest.isEmpty {
            lineHandler?(String(decoding: rest, as: UTF8.self))
        }
    }

    func collectedString() -> String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}

/// One-shot command execution with output capture, timeout, and timeout-kill.
enum Shell {
    static func run(
        _ program: String,
        _ arguments: [String],
        environment: [String: String]? = nil,
        timeout: TimeInterval? = 120
    ) async throws -> ExecOutcome {
        try await run(URL(fileURLWithPath: program), arguments, environment: environment, timeout: timeout)
    }

    static func run(
        _ program: URL,
        _ arguments: [String],
        environment: [String: String]? = nil,
        timeout: TimeInterval? = 120
    ) async throws -> ExecOutcome {
        let process = Process()
        process.executableURL = program
        process.arguments = arguments
        if let environment {
            var env = ProcessInfo.processInfo.environment
            for (key, value) in environment { env[key] = value }
            process.environment = env
        }
        process.standardInput = FileHandle.nullDevice

        let out = PipeAccumulator()
        let err = PipeAccumulator()
        process.standardOutput = out.pipe
        process.standardError = err.pipe

        do {
            try process.run()
        } catch {
            throw ShellError.launchFailed(path: program.path, reason: error.localizedDescription)
        }

        let waiter = ProcessWaiter()
        waiter.attach(process)

        try await withTaskCancellationHandler {
            if let timeout {
                try await awaitWithTimeout(process: process, waiter: waiter, timeout: timeout, program: program)
            } else {
                _ = await waiter.exitStatus()
                if Task.isCancelled {
                    await stopProcess(process, waiter: waiter)
                    throw CancellationError()
                }
            }
        } onCancel: {
            if process.isRunning {
                process.terminate()
            }
        }

        // Give the pipes a beat to deliver trailing bytes after termination.
        try? await Task.sleep(nanoseconds: 80_000_000)

        let status = process.terminationStatus
        return ExecOutcome(
            exitCode: status,
            stdout: out.collectedString(),
            stderr: err.collectedString()
        )
    }

    private static func stopProcess(_ process: Process, waiter: ProcessWaiter) async {
        if process.isRunning {
            process.terminate()
            let graceDeadline = Date().addingTimeInterval(0.5)
            while process.isRunning && Date() < graceDeadline {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        _ = await waiter.exitStatus()
    }

    private static func awaitWithTimeout(
        process: Process,
        waiter: ProcessWaiter,
        timeout: TimeInterval,
        program: URL
    ) async throws {
        // Single fully-cancellable child task: polls the process and the
        // deadline. The task group can therefore never block at scope exit.
        let timedOut: Bool = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                let deadline = Date().addingTimeInterval(timeout)
                while true {
                    if !process.isRunning { return false }
                    if Date() >= deadline { return true }
                    do {
                        try await Task.sleep(nanoseconds: 50_000_000)
                    } catch {
                        return false // cancelled
                    }
                }
            }
            let timedOut = await group.next() ?? false
            group.cancelAll()
            return timedOut
        }

        if timedOut {
            await stopProcess(process, waiter: waiter)
            throw ShellError.timedOut(program: program.lastPathComponent)
        }
        if Task.isCancelled {
            await stopProcess(process, waiter: waiter)
            throw CancellationError()
        }
        _ = await waiter.exitStatus()
    }

    /// True when the signal could be sent to a live pid.
    @discardableResult
    static func signal(pid: Int32, _ sig: Int32) -> Bool {
        kill(pid, sig) == 0
    }

    static func processAlive(pid: Int32) -> Bool {
        kill(pid, 0) == 0
    }
}

/// Tails a growing log file (rclone --log-file) and emits complete lines.
/// Unlike pipes, the file outlives this process: rclone keeps writing after
/// the app quits, which is exactly what lets mounts survive app exit.
final class LogFileTail: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    private var pending = Data()
    private let lineHandler: (@Sendable (String) -> Void)

    private var stopped = false

    init(url: URL, startAtEnd: Bool = false, onLine: @escaping @Sendable (String) -> Void) throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ShellError.launchFailed(path: url.path, reason: "log file does not exist")
        }
        handle = try FileHandle(forReadingFrom: url)
        if startAtEnd {
            _ = try? handle.seekToEnd()
        }
        lineHandler = onLine
        handle.readabilityHandler = { [weak self] handle in
            guard let self else { return }
            self.lock.lock()
            if self.stopped {
                self.lock.unlock()
                return
            }
            self.lock.unlock()
            let chunk = handle.availableData
            // Empty data does NOT mean EOF for a growing file: the writer
            // holds the file open and more data may arrive later.
            guard !chunk.isEmpty else { return }
            self.consume(chunk)
        }
    }

    private func consume(_ chunk: Data) {
        lock.lock()
        pending.append(chunk)
        var lines: [String] = []
        while let newline = pending.firstIndex(of: 0x0A) {
            var lineData = pending[pending.startIndex..<newline]
            if lineData.last == 0x0D { lineData = lineData.dropLast() }
            lines.append(String(decoding: lineData, as: UTF8.self))
            pending.removeSubrange(pending.startIndex...newline)
        }
        lock.unlock()
        lines.forEach { lineHandler($0) }
    }

    func stop() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        lock.unlock()
        // Handler first, then close: a mid-flight reader callback on the
        // handler queue finishes against an open fd, never a closed one.
        handle.readabilityHandler = nil
        try? handle.close()
    }
}

/// A long-lived subprocess that OpenMount may own from spawn to exit.
///
/// Two stdio modes:
/// - **Capturing** (`onLine` set): stdout/stderr are pipes merged into a
///   streaming callback and accumulated. Used for short-lived control
///   commands where output must be captured (rclone authorize).
/// - **Detached-friendly** (`onLine` nil): stdout/stderr are /dev/null and
///   output goes to a log file (rclone --log-file) tailed separately. Used
///   for MOUNT processes: they must survive the app's death - a broken-pipe
///   write after app quit kills rclone with SIGPIPE and leaves a stale NFS
///   mount (verified experimentally).
final class LiveProcess: @unchecked Sendable, Identifiable {
    let id = UUID()
    let process: Process
    private let waiter = ProcessWaiter()
    private let stdout: PipeAccumulator?
    private let stderr: PipeAccumulator?

    var pid: Int32 { process.processIdentifier }
    var isRunning: Bool { process.isRunning }

    init(
        program: URL,
        arguments: [String],
        environment: [String: String]? = nil,
        onLine: (@Sendable (String) -> Void)? = nil
    ) throws {
        let process = Process()
        process.executableURL = program
        process.arguments = arguments
        if let environment {
            var env = ProcessInfo.processInfo.environment
            for (key, value) in environment { env[key] = value }
            process.environment = env
        }
        process.standardInput = FileHandle.nullDevice

        if let onLine {
            let out = PipeAccumulator(lineHandler: onLine)
            let err = PipeAccumulator(lineHandler: onLine)
            process.standardOutput = out.pipe
            process.standardError = err.pipe
            self.stdout = out
            self.stderr = err
        } else {
            // Detached-friendly: null stdio, no accumulation. The process
            // must be killable by pid, loggable via --log-file, and immune
            // to broken-pipe death after this app exits.
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            self.stdout = nil
            self.stderr = nil
        }
        self.process = process

        do {
            try process.run()
        } catch {
            throw ShellError.launchFailed(path: program.path, reason: error.localizedDescription)
        }
        waiter.attach(process)
    }

    /// Waits for exit. With a timeout: SIGTERM after the timeout, 3 s grace,
    /// then SIGKILL. All waits use cancellation-safe polling so a process
    /// that ignores SIGTERM can never wedge a task group at scope exit.
    func exitStatus(timeout: TimeInterval? = nil) async -> Int32 {
        guard let timeout else { return await waiter.exitStatus() }

        let timedOut: Bool = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                let deadline = Date().addingTimeInterval(timeout)
                while true {
                    if !self.process.isRunning { return false }
                    if Date() >= deadline { return true }
                    do {
                        try await Task.sleep(nanoseconds: 50_000_000)
                    } catch {
                        return false
                    }
                }
            }
            let timedOut = await group.next() ?? false
            group.cancelAll()
            return timedOut
        }

        if timedOut {
            terminate()
            let killDeadline = Date().addingTimeInterval(3)
            while Date() < killDeadline {
                if !process.isRunning { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            if process.isRunning {
                forceKill()
            }
        }
        return await waiter.exitStatus()
    }

    /// Graceful stop (SIGTERM).
    func terminate() {
        if isRunning {
            process.terminate()
        }
    }

    func forceKill() {
        if isRunning {
            Shell.signal(pid: pid, SIGKILL)
        }
    }

    func stderrString() -> String {
        stderr?.collectedString() ?? ""
    }

    func stdoutString() -> String {
        stdout?.collectedString() ?? ""
    }
}
