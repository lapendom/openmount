// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Testing
import Foundation
#if canImport(OpenMount)
@testable import OpenMount
#endif

/// Shared pure utilities: architecture probe, log redaction predicate,
/// sanitizers, RingBuffer, SizeFormatter, PrivilegedError, and the
/// PrivilegedRunner command composition (driven through a fake osascript
/// so no test ever opens the administrator password dialog).
@Suite
struct UtilitiesMoreTests {

    private func makeFakeOsascript(exitCode: Int32, stderr: String) -> (path: String, argsLog: URL, root: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("openmount-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let argsLog = root.appendingPathComponent("osascript-args.log")
        let fake = root.appendingPathComponent("osascript")
        var body = "#!/bin/bash\n"
        body += "printf '%s\\n' \"$@\" >> \"\(argsLog.path)\"\n"
        body += "printf '%s\\n' \"\(stderr)\" >&2\n"
        body += "exit \(exitCode)\n"
        try? body.data(using: .utf8)?.write(to: fake)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fake.path)
        return (fake.path, argsLog, root)
    }

    // MARK: System.cpuArch

    /// The architecture probe returns exactly the two rclone download
    /// names, mapped from the real uname machine string.
    @Test func cpuArchIsARcloneDownloadName() {
        #expect(System.cpuArch == "arm64" || System.cpuArch == "amd64")
        #if arch(arm64)
        #expect(System.cpuArch == "arm64")
        #else
        #expect(System.cpuArch == "amd64")
        #endif
    }

    // MARK: LogRedaction

    /// Secret-shaped lines are redacted: token keys, value-shaped password
    /// keys, JSON blobs, and rclone debug direction markers.
    @Test(arguments: [
        "{\"access_token\":\"ya29.secret\"}",
        "token = {\"refresh_token\":\"1//xyz\"}",
        "password=hunter2",
        "password: hunter2",
        "\"password\": \"hunter2\"",
        "{\"Name\":\"gdrive\",\"Type\":\"drive\"}",
        "---> Debug: POST /session",
        "<--- response body",
    ])
    func secretShapedLinesAreRedacted(line: String) {
        #expect(!LogRedaction.isSafe(line: line))
    }

    /// Ordinary rclone output stays visible, including error text that
    /// merely mentions the bare word "password" (SSH auth failures).
    @Test(arguments: [
        "NOTICE: Mounted gdrive: as /Volumes/Google Drive",
        "2026/11/29 20:18:51 Failed to start: SSH: attempted methods [none password]",
        "Transferred: 12 MiB / 1 GiB, 1%, 0 B/s",
        "Directory creation failed: 409 Conflict",
        "pass: my password value",
    ])
    func ordinaryLinesStayVisible(line: String) {
        #expect(LogRedaction.isSafe(line: line))
    }

    @Test func redactionIsCaseInsensitive() {
        #expect(!LogRedaction.isSafe(line: "PASSWORD=upper case leak"))
        #expect(!LogRedaction.isSafe(line: "{\"ACCESS_TOKEN\":\"x\"}"))
    }

    // MARK: VolumeNameSanitizer

    @Test(arguments: [
        ("Google Drive", "Google Drive"),
        ("  spaced  name  ", "spaced name"),
        ("back/up:name", "backupname"),
        ("tab\tand\nnewline", "tabandnewline"),
        ("dots.in.middle", "dots.in.middle"),
        ("...leading.dots", "leading.dots"),
        ("trailing.dots...", "trailing.dots"),
        ("h\u{00e9}llo w\u{00f6}rld", "h\u{00e9}llo w\u{00f6}rld"),
        ("hyphen_and_underscore", "hyphen_and_underscore"),
        ("   ", "Drive"),
        ("///", "Drive"),
        (".", "Drive"),
    ])
    func volumeNamesAreFinderFriendly(raw: String, expected: String) {
        #expect(VolumeNameSanitizer.sanitize(raw) == expected)
    }

    @Test func volumeNameIsCappedAtSixtyFourCharacters() {
        let long = String(repeating: "a", count: 100)
        #expect(VolumeNameSanitizer.sanitize(long).count == 64)
        #expect(VolumeNameSanitizer.sanitize(long) == String(repeating: "a", count: 64))
    }

    // MARK: RemoteNameSanitizer

    @Test(arguments: [
        ("Google Drive", "google-drive"),
        ("MiXeD Case Name", "mixed-case-name"),
        ("dots.and.dashes-already", "dots-and-dashes-already"),
        ("-leading-dash", "leading-dash"),
        ("trailing-dash-", "trailing-dash"),
        ("special!@#chars", "specialchars"),
        ("", "drive"),
        ("   ", "drive"),
        ("---", "drive"),
    ])
    func remoteNamesAreLowercaseSlugs(raw: String, expected: String) {
        #expect(RemoteNameSanitizer.sanitize(raw) == expected)
    }

    @Test func remoteNameIsCappedAtFortyEightCharactersAndReTrimsDashes() {
        let long = String(repeating: "x", count: 60)
        #expect(RemoteNameSanitizer.sanitize(long) == String(repeating: "x", count: 48))
        // Truncation at 48 can leave a trailing dash; it is trimmed again.
        let truncatesToTrailingDash = String(repeating: "y", count: 47) + "-zzz"
        #expect(RemoteNameSanitizer.sanitize(truncatesToTrailingDash) == String(repeating: "y", count: 47))
    }

    // MARK: RingBuffer

    @Test func ringBufferKeepsTheMostRecentLinesWithinCapacity() {
        let buffer = RingBuffer(capacity: 3)
        buffer.append("one")
        buffer.append("two")
        buffer.append("three")
        buffer.append("four")
        #expect(buffer.snapshot == ["two", "three", "four"])
    }

    @Test func ringBufferCapacityIsAtLeastOne() {
        let buffer = RingBuffer(capacity: 0)
        buffer.append("only")
        buffer.append("latest")
        #expect(buffer.snapshot == ["latest"])
    }

    @Test func ringBufferDefaultsToFourHundredLines() {
        let buffer = RingBuffer()
        for index in 0..<450 {
            buffer.append("line \(index)")
        }
        #expect(buffer.snapshot.count == 400)
        #expect(buffer.snapshot.first == "line 50")
        #expect(buffer.snapshot.last == "line 449")
    }

    @Test func ringBufferClearEmptiesTheSnapshot() {
        let buffer = RingBuffer(capacity: 2)
        buffer.append("a")
        buffer.append("b")
        #expect(!buffer.snapshot.isEmpty)
        buffer.clear()
        #expect(buffer.snapshot.isEmpty)
        // The buffer stays usable after a clear.
        buffer.append("c")
        #expect(buffer.snapshot == ["c"])
    }

    // MARK: SizeFormatter

    /// ByteCountFormatter with .file count style: zero reads "Zero KB",
    /// and values landing on whole units round to KB, MB, and GB. Whole
    /// units only so the expectation is independent of the user locale's
    /// decimal separator.
    @Test(arguments: [
        (Int64(0), "Zero KB"),
        (Int64(1024), "1 KB"),
        (Int64(1_048_576), "1 MB"),
        (Int64(2_000_000_000), "2 GB"),
    ])
    func sizeFormatterRendersFileStyleUnits(bytes: Int64, expected: String) {
        #expect(SizeFormatter.string(fromBytes: bytes) == expected)
    }

    // MARK: PrivilegedError

    @Test func cancelledErrorMessage() {
        #expect(PrivilegedError.cancelled.errorDescription == "Administrator authorization was cancelled.")
    }

    @Test(arguments: [
        (Int32(1), "boom", "Privileged command failed (exit 1): boom"),
        (Int32(42), "mount point busy\n", "Privileged command failed (exit 42): mount point busy"),
    ])
    func failedErrorMessageTrimsTheStderr(exitCode: Int32, message: String, expected: String) {
        let error = PrivilegedError.failed(exitCode: exitCode, message: message)
        #expect(error.errorDescription == expected)
    }

    @Test func failedErrorMessageFallsBackForBlankStderr() {
        let error = PrivilegedError.failed(exitCode: 7, message: "   \n\t ")
        #expect(error.errorDescription == "Privileged command failed (exit 7): unknown error")
    }

    @Test func privilegedErrorsCompareByCaseAndPayload() {
        #expect(PrivilegedError.cancelled == .cancelled)
        #expect(PrivilegedError.cancelled != .failed(exitCode: 0, message: ""))
        #expect(PrivilegedError.failed(exitCode: 1, message: "x") == .failed(exitCode: 1, message: "x"))
        #expect(PrivilegedError.failed(exitCode: 1, message: "x") != .failed(exitCode: 2, message: "x"))
    }

    // MARK: PrivilegedRunner

    /// A successful osascript run returns without throwing, and the
    /// composed AppleScript is exactly "do shell script <literal> with
    /// administrator privileges" with the command as a double-quoted
    /// AppleScript literal.
    @Test func privilegedRunnerComposesTheAdminScriptAndSucceedsOnExitZero() async throws {
        let fake = makeFakeOsascript(exitCode: 0, stderr: "")
        defer { try? FileManager.default.removeItem(at: fake.root) }

        try await PrivilegedRunner.run("mkdir -p '/Volumes/My Drive'", osascriptPath: fake.path)

        let logged = try String(contentsOf: fake.argsLog, encoding: .utf8)
        #expect(logged == "-e\ndo shell script \"mkdir -p '/Volumes/My Drive'\" with administrator privileges\n")
    }

    /// AppleScript string escaping: backslashes and double quotes inside
    /// the command are escaped before composition.
    @Test func privilegedRunnerEscapesQuotesAndBackslashesInTheCommand() async throws {
        let fake = makeFakeOsascript(exitCode: 0, stderr: "")
        defer { try? FileManager.default.removeItem(at: fake.root) }

        let command = "echo \"a \\ b\""
        try await PrivilegedRunner.run(command, osascriptPath: fake.path)

        let logged = try String(contentsOf: fake.argsLog, encoding: .utf8)
        #expect(logged == "-e\ndo shell script \"echo \\\"a \\\\ b\\\"\" with administrator privileges\n")
    }

    /// osascript's cancel report ("User canceled") maps to .cancelled.
    @Test func privilegedRunnerMapsUserCanceledToCancelled() async throws {
        let fake = makeFakeOsascript(exitCode: 1, stderr: "User canceled.")
        defer { try? FileManager.default.removeItem(at: fake.root) }

        await #expect(throws: PrivilegedError.cancelled) {
            try await PrivilegedRunner.run("mkdir -p /Volumes/X", osascriptPath: fake.path)
        }
    }

    /// The osascript error code -128 (user canceled) also maps to
    /// .cancelled, however phrased.
    @Test func privilegedRunnerMapsErrorDash128ToCancelled() async throws {
        let fake = makeFakeOsascript(exitCode: 1, stderr: "execution error: (-128)")
        defer { try? FileManager.default.removeItem(at: fake.root) }

        await #expect(throws: PrivilegedError.cancelled) {
            try await PrivilegedRunner.run("mkdir -p /Volumes/X", osascriptPath: fake.path)
        }
    }

    /// Any other failure carries the exit code and raw stderr through to
    /// the caller.
    @Test func privilegedRunnerSurfacesExitCodeAndStderrAsFailed() async throws {
        let fake = makeFakeOsascript(exitCode: 3, stderr: "mkdir: /Volumes/X: File exists")
        defer { try? FileManager.default.removeItem(at: fake.root) }

        await #expect(throws: PrivilegedError.failed(exitCode: 3, message: "mkdir: /Volumes/X: File exists\n")) {
            try await PrivilegedRunner.run("mkdir -p /Volumes/X", osascriptPath: fake.path)
        }
    }

    // MARK: Shell quoting helpers

    @Test(arguments: [
        ("plain", "'plain'"),
        ("it's", "'it'\\''s'"),
        ("", "''"),
        ("a b/c", "'a b/c'"),
    ])
    func shEscapedWrapsInSingleQuotesWithTheDance(input: String, expected: String) {
        #expect(PrivilegedRunner.shEscaped(input) == expected)
    }

    @Test(arguments: [
        ("plain", "\"plain\""),
        ("say \"hi\"", "\"say \\\"hi\\\"\""),
        ("back\\slash", "\"back\\\\slash\""),
        ("", "\"\""),
    ])
    func appleScriptLiteralEscapesQuotesAndBackslashes(input: String, expected: String) {
        #expect(PrivilegedRunner.appleScriptLiteral(from: input) == expected)
    }
}
