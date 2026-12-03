import Testing
import Foundation
#if canImport(OpenMount)
@testable import OpenMount
#endif

/// Exercises the real process engine on this machine (no mocks):
/// output capture, exit codes, timeout-kill behavior, line streaming.
@Suite
struct ShellTests {
    @Test func runEchoCapturesOutput() async throws {
        let outcome = try await Shell.run("/usr/bin/printf", ["%s\n%s", "hello", "world"], timeout: 10)
        #expect(outcome.exitCode == 0)
        #expect(outcome.stdout == "hello\nworld")
    }

    @Test func runReportsNonZeroExit() async throws {
        let outcome = try await Shell.run("/usr/bin/false", [], timeout: 10)
        #expect(outcome.exitCode != 0)
        #expect(!outcome.succeeded)
    }

    @Test func runMissingBinaryThrows() async {
        do {
            _ = try await Shell.run("/nonexistent/definitely-missing-binary", [], timeout: 5)
            Issue.record("expected launchFailed")
        } catch let error as ShellError {
            guard case .launchFailed = error else {
                Issue.record("wrong error: \(error)")
                return
            }
        } catch {
            Issue.record("wrong error type: \(error)")
        }
    }

    @Test func timeoutKillsLongRunningProcess() async {
        do {
            // 10s sleep with a 0.5s timeout must throw after killing the child.
            _ = try await Shell.run("/bin/sleep", ["10"], timeout: 0.5)
            Issue.record("expected timedOut")
        } catch let error as ShellError {
            guard case .timedOut = error else {
                Issue.record("wrong error: \(error)")
                return
            }
        } catch {
            Issue.record("wrong error type: \(error)")
        }
    }

    @Test func taskCancellationKillsChildProcessPromptly() async throws {
        let task = Task {
            try await Shell.run("/bin/sleep", ["30"], timeout: 30)
        }
        try await Task.sleep(nanoseconds: 150_000_000)
        let startedCancel = Date()
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("expected CancellationError")
        } catch is CancellationError {
            #expect(Date().timeIntervalSince(startedCancel) < 3.0)
        } catch {
            Issue.record("wrong error type: \(error)")
        }
    }

    @Test func liveProcessStreamsLinesAndExits() async throws {
        let collected = LockedLines()
        let process = try LiveProcess(
            program: URL(fileURLWithPath: "/usr/bin/printf"),
            arguments: ["%s\n%s\n", "line1", "line2"]
        ) { line in
            collected.append(line)
        }
        let code = await process.exitStatus(timeout: 10)
        #expect(code == 0)
        // Pipe readers may deliver trailing lines just after exit.
        for _ in 0..<20 {
            if collected.lines.count >= 2 { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        #expect(collected.lines == ["line1", "line2"])
    }

    @Test func liveProcessForceKill() async throws {
        let process = try LiveProcess(
            program: URL(fileURLWithPath: "/bin/sleep"),
            arguments: ["30"]
        ) { _ in }
        #expect(process.isRunning)
        process.forceKill()
        let code = await process.exitStatus(timeout: 5)
        #expect(code != 0)
        #expect(!process.isRunning)
    }

    @Test func ringBufferCapsCapacity() {
        let buffer = RingBuffer(capacity: 5)
        for index in 0..<20 {
            buffer.append("line \(index)")
        }
        #expect(buffer.snapshot.count == 5)
        #expect(buffer.snapshot.last == "line 19")
    }

    @Test func volumeNameUniquenessHelper() {
        // Guard rails for the /Volumes surface: no separators, no leading dot.
        #expect(!VolumeNameSanitizer.sanitize("weird/name").contains("/"))
        #expect(!VolumeNameSanitizer.sanitize("weird:name").contains(":"))
        #expect(!VolumeNameSanitizer.sanitize(".DS_Store").hasPrefix("."))
    }
}

/// Thread-safe line collector for streaming assertions.
final class LockedLines: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var lines: [String] = []

    func append(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        lines.append(line)
    }
}

/// The privileged-runner escaping helpers guard the only admin-command
/// surface in the app (osascript do-shell-script). Exact-match contract.
@Suite
struct EscapeHelperTests {
    @Test func shEscapingWrapsAndEscapesSingleQuotes() {
        #expect(PrivilegedRunner.shEscaped("plain") == "'plain'")
        #expect(PrivilegedRunner.shEscaped("it's") == "'it'\\''s'")
        #expect(PrivilegedRunner.shEscaped("mkdir -p '/Volumes/My Drive'") == "'mkdir -p '\\''/Volumes/My Drive'\\'''")
    }

    @Test func shEscapingRoundTripsThroughShell() async throws {
        // The privileged pipeline contract: osascript runs the command via
        // `sh -c <command>` where each argument is individually sh-quoted.
        // Execute exactly that and prove the marker survives intact.
        let marker = "round trip it's ok"
        let command = "/usr/bin/printf %s " + PrivilegedRunner.shEscaped(marker)
        let outcome = try await Shell.run("/bin/sh", ["-c", command], timeout: 10)
        #expect(outcome.succeeded)
        #expect(outcome.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == marker)
    }

    @Test func appleScriptLiteralEscapesQuotesAndBackslashes() {
        #expect(PrivilegedRunner.appleScriptLiteral(from: "plain") == "\"plain\"")
        #expect(PrivilegedRunner.appleScriptLiteral(from: "a\"b") == "\"a\\\"b\"")
        #expect(PrivilegedRunner.appleScriptLiteral(from: "a\\b") == "\"a\\\\b\"")
    }
}
