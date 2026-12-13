// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Testing
import Foundation
import Darwin

#if canImport(OpenMount)
@testable import OpenMount
#endif

/// Remaining Shell concurrency edges: timeout error surfacing, the
/// timeout SIGKILL escalation for TERM-ignoring processes, the no-timeout
/// path, ProcessWaiter re-attach and attach-after-exit, PipeAccumulator
/// trailing-line flush, LogFileTail missing-file and double-stop, and
/// LiveProcess exitStatus cancellation plus force-kill ladder.
@Suite
struct ShellMoreTests {

    @Test func timeoutErrorSurfacesItsDescription() async {
        do {
            _ = try await Shell.run("/bin/sleep", ["2"], timeout: 0.3)
            Issue.record("expected a timeout")
        } catch let error as ShellError {
            #expect(error.localizedDescription.contains("sleep timed out"))
        } catch {
            Issue.record("unexpected error type: \(error)")
        }
    }

    @Test func timeoutSIGKillsATermIgnoringProcess() async throws {
        // trap '' TERM makes the process survive the graceful terminate;
        // the escalation must SIGKILL it.
        let fx = Fixtures()
        defer { fx.cleanup() }
        let script = fx.root.appendingPathComponent("term-immune.sh")
        try "#!/bin/bash\ntrap '' TERM\nsleep 30\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let start = Date()
        do {
            _ = try await Shell.run(script.path, [], timeout: 0.3)
            Issue.record("expected a timeout")
        } catch {
            // The point is the escalation path, not the error.
        }
        #expect(Date().timeIntervalSince(start) < 20)
    }

    @Test func runWithoutTimeoutWaitsForCompletion() async throws {
        let outcome = try await Shell.run("/bin/echo", ["no-timeout"], timeout: nil)
        #expect(outcome.succeeded)
        #expect(outcome.stdout.contains("no-timeout"))
    }

    @Test func processWaiterIgnoresASecondAttach() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/echo")
        process.arguments = ["re-attach"]
        process.standardOutput = FileHandle.nullDevice
        try process.run()

        let waiter = ProcessWaiter()
        waiter.attach(process)
        waiter.attach(process) // Second attach: the guard path, no-op.

        let status = await waiter.exitStatus()
        #expect(status == 0)
    }

    @Test func processWaiterAttachesToAnAlreadyExitedProcess() async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/echo")
        process.arguments = ["done"]
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        // Let it exit BEFORE attaching: the handler must fire immediately.
        // Poll (a fixed sleep raced the exit on slow runners).
        let exitDeadline = Date().addingTimeInterval(5)
        while process.isRunning && Date() < exitDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(!process.isRunning)

        let waiter = ProcessWaiter()
        waiter.attach(process)

        let status = await waiter.exitStatus()
        #expect(status == 0)
    }

    @Test func pipeAccumulatorFlushesATrailingLineWithoutNewline() throws {
        // Class box: a captured var array trips the Swift 6
        // concurrent-mutation warning in CI logs.
        final class LineBox: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []
            var all: [String] {
                lock.lock()
                defer { lock.unlock() }
                return items
            }
            func append(_ line: String) {
                lock.lock()
                items.append(line)
                lock.unlock()
            }
        }
        let box = LineBox()
        let accumulator = PipeAccumulator(lineHandler: { line in
            box.append(line)
        })

        try accumulator.pipe.fileHandleForWriting.write(contentsOf: Data("no newline here".utf8))
        try accumulator.pipe.fileHandleForWriting.close() // EOF: flush path.

        // The readability handler runs on its own queue; wait for the flush.
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if box.all.count == 1 { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        #expect(box.all == ["no newline here"])
    }

    @Test func logFileTailThrowsForAMissingFile() {
        let url = URL(fileURLWithPath: "/nonexistent/om-test.log")
        #expect(throws: ShellError.launchFailed(
            path: "/nonexistent/om-test.log",
            reason: "log file does not exist"
        )) {
            _ = try LogFileTail(url: url, onLine: { _ in })
        }
    }

    @Test func logFileTailStopIsIdempotent() throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let url = fx.root.appendingPathComponent("tail.log")
        try "line one\n".write(to: url, atomically: true, encoding: .utf8)

        let tail = try LogFileTail(url: url) { _ in }
        tail.stop()
        tail.stop() // Second stop: the guard path, no-op.
    }

    @Test func liveBinaryTableReflectsTheRealEnvironment() {
        let live = SystemBinaries.live
        #expect(live.diskutil == "/usr/sbin/diskutil")
        #expect(live.environmentPath == (ProcessInfo.processInfo.environment["PATH"] ?? ""))
        #expect(live.rcloneSearchPaths.contains("/opt/homebrew/bin/rclone"))
        #expect(live.brewSearchPaths.contains("/opt/homebrew/bin/brew"))
    }

    @Test func liveProcessExitStatusSurvivesTaskCancellation() async throws {
        let process = try LiveProcess(program: URL(fileURLWithPath: "/bin/sleep"), arguments: ["1"])
        let task = Task { await process.exitStatus(timeout: 60) }
        // Cancel while the process is alive: the poller's sleep throws, the
        // cancelled branch returns, and the final wait still resolves when
        // the process exits on its own.
        try await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()
        let status = await task.value
        #expect(status == 0)
    }

    @Test func shellRunSurvivesTaskCancellation() async throws {
        // Covers awaitWithTimeout's cancelled-poller branch directly:
        // cancellation loses the deadline but never the final wait -
        // the run resolves with the process's own exit status once it
        // exits by itself. Before the exit watcher learned to detach
        // from the watcher registry, its self-cancellation exercised
        // this branch accidentally; the branch is pinned on purpose
        // now that the watcher stays uncancelled.
        let start = Date()
        let task = Task {
            try await Shell.run(
                URL(fileURLWithPath: "/bin/sleep"), ["2"], timeout: 30)
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        task.cancel()
        let outcome = try await task.value
        #expect(outcome.succeeded)
        #expect(Date().timeIntervalSince(start) >= 1.9)
    }

    @Test func liveProcessExitStatusSIGKillsATermImmuneProcess() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let script = fx.root.appendingPathComponent("term-immune-live.sh")
        try "#!/bin/bash\ntrap '' TERM\nsleep 30\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let process = try LiveProcess(program: script, arguments: [])
        let start = Date()
        let status = await process.exitStatus(timeout: 0.3)
        #expect(status != 0)
        #expect(Date().timeIntervalSince(start) < 20)
    }

    @Test func liveProcessExitStatusDrainsStdoutAndStderrBeforeReturning() async throws {
        let outPayload = String(repeating: "stdout-chunk-", count: 300)
        let errPayload = String(repeating: "stderr-chunk-", count: 300)
        for _ in 0..<20 {
            let collected = LockedLines()
            let process = try LiveProcess(
                program: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", #"printf "%s\n" "$1"; printf "%s\n" "$2" >&2"#, "_", outPayload, errPayload]
            ) { line in
                collected.append(line)
            }
            let code = await process.exitStatus()
            #expect(code == 0)
            #expect(process.stdoutString() == outPayload + "\n")
            #expect(process.stderrString() == errPayload + "\n")
            let lines = collected.lines
            #expect(lines.contains(outPayload))
            #expect(lines.contains(errPayload))
        }
    }

    @Test func pipeAccumulatorWaitForEOFReturnsImmediatelyAfterClose() async throws {
        let accumulator = PipeAccumulator()
        try accumulator.pipe.fileHandleForWriting.write(contentsOf: Data("fast-eof".utf8))
        try accumulator.pipe.fileHandleForWriting.close()

        await accumulator.waitForEOF(timeout: 2.0)
        #expect(accumulator.collectedString() == "fast-eof")

        let start = Date()
        await accumulator.waitForEOF(timeout: 2.0)
        #expect(Date().timeIntervalSince(start) < 0.1)
        #expect(accumulator.collectedString() == "fast-eof")
    }

    @Test func pipeAccumulatorWaitForEOFWaitsForDelayedClose() async throws {
        let collected = LockedLines()
        let accumulator = PipeAccumulator(lineHandler: { line in
            collected.append(line)
        })
        let writer = Task {
            try? await Task.sleep(nanoseconds: 150_000_000)
            try? accumulator.pipe.fileHandleForWriting.write(contentsOf: Data("first-line\ntrailing".utf8))
            try? accumulator.pipe.fileHandleForWriting.close()
        }
        await accumulator.waitForEOF(timeout: 5.0)
        await writer.value
        #expect(accumulator.collectedString() == "first-line\ntrailing")
        #expect(collected.lines == ["first-line", "trailing"])
    }

    @Test func pipeAccumulatorWaitForEOFTimesOutAndDetachesWhenWriteEndStaysOpen() async throws {
        let collected = LockedLines()
        let accumulator = PipeAccumulator(lineHandler: { line in
            collected.append(line)
        })
        defer { try? accumulator.pipe.fileHandleForWriting.close() }
        try accumulator.pipe.fileHandleForWriting.write(contentsOf: Data("partial-without-newline".utf8))

        // Wait for readabilityHandler to consume the written bytes before
        // starting the short EOF timeout so CI dispatch latency cannot flake.
        let deliveryDeadline = Date().addingTimeInterval(2.0)
        while accumulator.collectedString() != "partial-without-newline" && Date() < deliveryDeadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(accumulator.collectedString() == "partial-without-newline")

        let start = Date()
        await accumulator.waitForEOF(timeout: 0.15)
        #expect(Date().timeIntervalSince(start) < 1.5)
        #expect(accumulator.pipe.fileHandleForReading.readabilityHandler == nil)
        #expect(accumulator.collectedString() == "partial-without-newline")
        #expect(collected.lines == ["partial-without-newline"])

        let secondStart = Date()
        await accumulator.waitForEOF(timeout: 2.0)
        #expect(Date().timeIntervalSince(secondStart) < 0.1)
    }

    @Test func pipeAccumulatorWaitForEOFUnwindsOnTaskCancellation() async throws {
        let accumulator = PipeAccumulator()
        defer { try? accumulator.pipe.fileHandleForWriting.close() }

        let start = Date()
        let task = Task { await accumulator.waitForEOF(timeout: 10.0) }
        try await Task.sleep(nanoseconds: 30_000_000)
        task.cancel()
        await task.value
        #expect(Date().timeIntervalSince(start) < 1.0)
        #expect(accumulator.pipe.fileHandleForReading.readabilityHandler != nil)

        try accumulator.pipe.fileHandleForWriting.close()
        await accumulator.waitForEOF(timeout: 2.0)
    }

    @Test func shellRunReturnsBoundedWhenGrandchildKeepsPipesOpen() async throws {
        var fx = Fixtures()
        fx.killsLeakedProcessesOnCleanup = true
        defer { fx.cleanup() }
        let pidFile = fx.root.appendingPathComponent("grandchild.pid")
        defer {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8),
               let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                _ = Shell.signal(pid: pid, SIGKILL)
            }
        }
        let start = Date()
        let outcome = try await Shell.run(
            "/bin/sh",
            ["-c", "printf 'parent-out'; sleep 10 & echo $! > '\(pidFile.path)'"],
            timeout: 10
        )
        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout == "parent-out")
        #expect(Date().timeIntervalSince(start) < 5.0)
    }
}
