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
        let alreadyExited = !process.isRunning
        lock.unlock()

        process.terminationHandler = { [weak self] finished in
            self?.finish(finished.terminationStatus)
        }
        if alreadyExited {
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

    /// Suspends until the process exits; returns its exit status.
    func exitStatus() async -> Int32 {
        lock.lock()
        if exited {
            let st = status
            lock.unlock()
            return st
        }
        lock.unlock()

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

        if let timeout {
            try await awaitWithTimeout(process: process, waiter: waiter, timeout: timeout, program: program)
        } else {
            _ = await waiter.exitStatus()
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
            // Grace, then force, then wait for the exit.
            process.terminate()
            try? await Task.sleep(nanoseconds: 500_000_000)
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        _ = await waiter.exitStatus()
        if timedOut {
            throw ShellError.timedOut(program: program.lastPathComponent)
        }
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

/// A long-lived subprocess (an rclone mount) that OpenMount owns from
/// spawn to exit. All log lines from stdout and stderr are merged into
/// one streaming callback.
final class LiveProcess: @unchecked Sendable, Identifiable {
    let id = UUID()
    let process: Process
    private let waiter = ProcessWaiter()
    private let stdout: PipeAccumulator
    private let stderr: PipeAccumulator

    var pid: Int32 { process.processIdentifier }
    var isRunning: Bool { process.isRunning }

    init(
        program: URL,
        arguments: [String],
        environment: [String: String]? = nil,
        onLine: @escaping @Sendable (String) -> Void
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

        let out = PipeAccumulator(lineHandler: onLine)
        let err = PipeAccumulator(lineHandler: onLine)
        process.standardOutput = out.pipe
        process.standardError = err.pipe
        self.process = process
        self.stdout = out
        self.stderr = err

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
        stderr.collectedString()
    }

    func stdoutString() -> String {
        stdout.collectedString()
    }
}
