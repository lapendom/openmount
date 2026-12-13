// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Foundation
import Testing
#if canImport(OpenMount)
@testable import OpenMount
#endif

@Suite
struct AppUpdateMonitorTests {

    private final class FakeRunningApp: TerminatableApp {
        let processIdentifier: pid_t
        var isTerminated: Bool
        private(set) var terminateCalls = 0

        init(pid: pid_t, terminated: Bool = false) {
            self.processIdentifier = pid
            self.isTerminated = terminated
        }

        @discardableResult
        func terminate() -> Bool {
            terminateCalls += 1
            return true
        }
    }

    private func makeFakeAppBundle(
        in root: URL,
        name: String = "OpenMount.app",
        version: String? = "0.6.0",
        writeExecutable: Bool = true
    ) throws -> (bundleURL: URL, executableURL: URL) {
        let bundleURL = root.appendingPathComponent(name)
        let contentsURL = bundleURL.appendingPathComponent("Contents")
        let macosURL = contentsURL.appendingPathComponent("MacOS")
        try FileManager.default.createDirectory(at: macosURL, withIntermediateDirectories: true)

        let executableURL = macosURL.appendingPathComponent("OpenMount")
        if writeExecutable {
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executableURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableURL.path)
        }

        if let version {
            let plist: [String: Any] = [
                "CFBundleIdentifier": Brand.bundleIdentifier,
                "CFBundleExecutable": "OpenMount",
                "CFBundleShortVersionString": version,
                "CFBundleVersion": "600",
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: contentsURL.appendingPathComponent("Info.plist"))
        }
        return (bundleURL, executableURL)
    }

    @MainActor
    @Test func snapshotReadReadsInodeAndFreshVersionFromDisk() throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let (bundleURL, executableURL) = try makeFakeAppBundle(in: fx.root, version: "0.6.0")

        let first = AppBundleSnapshot.read(bundleURL: bundleURL, executableURL: executableURL)
        #expect(first.bundleURL == bundleURL)
        #expect(first.executableURL == executableURL)
        #expect(first.inode != nil)
        #expect(first.version == "0.6.0")

        let monitor = AppUpdateMonitor(initial: first)
        monitor.checkForReplacedBundle()
        #expect(monitor.installedUpdateVersion == nil)

        // Replacing the bundle on disk changes both inode and fresh plist version.
        let replacementURL = fx.root.appendingPathComponent("OpenMount.app.new")
        _ = try makeFakeAppBundle(in: fx.root, name: "OpenMount.app.new", version: "0.7.0")
        try FileManager.default.removeItem(at: bundleURL)
        try FileManager.default.moveItem(at: replacementURL, to: bundleURL)

        let second = AppBundleSnapshot.read(bundleURL: bundleURL, executableURL: executableURL)
        #expect(second.inode != nil)
        #expect(second.inode != first.inode)
        #expect(second.version == "0.7.0")

        monitor.checkForReplacedBundle()
        #expect(monitor.installedUpdateVersion == "0.7.0")

        // Missing files return nil inode and nil version safely.
        let missing = AppBundleSnapshot.read(
            bundleURL: fx.root.appendingPathComponent("Absent.app"),
            executableURL: fx.root.appendingPathComponent("Absent.app/Contents/MacOS/OpenMount")
        )
        #expect(missing.inode == nil)
        #expect(missing.version == nil)
    }

    @Test func snapshotFromBundleReturnsNilForNonAppAndSnapshotForAppBundle() throws {
        // Test runner binary is not inside a .app bundle.
        #expect(AppBundleSnapshot.fromBundle(.main) == nil)

        let fx = Fixtures()
        defer { fx.cleanup() }
        let (bundleURL, _) = try makeFakeAppBundle(in: fx.root, version: "0.6.0")
        let loaded = try #require(Bundle(url: bundleURL))
        let snapshot = try #require(AppBundleSnapshot.fromBundle(loaded))
        #expect(snapshot.bundleURL.standardizedFileURL == bundleURL.standardizedFileURL)
        #expect(snapshot.inode != nil)
        #expect(snapshot.version == "0.6.0")
    }

    @MainActor
    @Test func checkForReplacedBundleDetectsInodeChangeAndVersionChangeAndClearsWhenUnchanged() {
        let bundleURL = URL(fileURLWithPath: "/Applications/OpenMount.app")
        let execURL = bundleURL.appendingPathComponent("Contents/MacOS/OpenMount")

        // Nil initial snapshot is a safe no-op.
        let disabled = AppUpdateMonitor()
        disabled.checkForReplacedBundle()
        #expect(disabled.installedUpdateVersion == nil)

        let initial = AppBundleSnapshot(bundleURL: bundleURL, executableURL: execURL, inode: 100, version: "0.6.0")
        var current = initial
        let monitor = AppUpdateMonitor(initial: initial, reader: { _, _ in current })

        // Unchanged -> nil.
        monitor.checkForReplacedBundle()
        #expect(monitor.installedUpdateVersion == nil)

        // Transient missing inode during mid-swap -> ignored (no false banner).
        current = AppBundleSnapshot(bundleURL: bundleURL, executableURL: execURL, inode: nil, version: nil)
        monitor.checkForReplacedBundle()
        #expect(monitor.installedUpdateVersion == nil)

        // Inode changed with new readable version -> surfaces version.
        current = AppBundleSnapshot(bundleURL: bundleURL, executableURL: execURL, inode: 200, version: "0.6.1")
        monitor.checkForReplacedBundle()
        #expect(monitor.installedUpdateVersion == "0.6.1")

        // Inode changed without readable version -> empty string triggers generic copy.
        current = AppBundleSnapshot(bundleURL: bundleURL, executableURL: execURL, inode: 300, version: nil)
        monitor.checkForReplacedBundle()
        #expect(monitor.installedUpdateVersion == "")

        // Same inode, changed version -> detected.
        current = AppBundleSnapshot(bundleURL: bundleURL, executableURL: execURL, inode: 100, version: "0.7.0")
        monitor.checkForReplacedBundle()
        #expect(monitor.installedUpdateVersion == "0.7.0")

        // Back to original -> clears banner.
        current = initial
        monitor.checkForReplacedBundle()
        #expect(monitor.installedUpdateVersion == nil)
    }

    @MainActor
    @Test func restartToApplyUpdateSetsFlagAndCallsRelauncherThenTerminator() {
        // Guard branch when unconfigured.
        let disabled = AppUpdateMonitor()
        disabled.restartToApplyUpdate()
        #expect(!disabled.isRestartingForUpdate)

        let bundleURL = URL(fileURLWithPath: "/Applications/OpenMount.app")
        let execURL = bundleURL.appendingPathComponent("Contents/MacOS/OpenMount")
        let initial = AppBundleSnapshot(bundleURL: bundleURL, executableURL: execURL, inode: 100, version: "0.6.0")

        var events: [String] = []
        var relaunchedURL: URL?
        let happy = AppUpdateMonitor(
            initial: initial,
            relauncher: { url in
                relaunchedURL = url
                events.append("relaunch")
            },
            terminator: {
                events.append("terminate")
            }
        )
        happy.restartToApplyUpdate()
        #expect(happy.isRestartingForUpdate)
        #expect(relaunchedURL == bundleURL)
        #expect(events == ["relaunch", "terminate"])

        // Throwing relauncher resets isRestartingForUpdate and skips termination.
        struct LaunchBoom: Error {}
        var terminatedOnError = false
        let failing = AppUpdateMonitor(
            initial: initial,
            relauncher: { _ in throw LaunchBoom() },
            terminator: { terminatedOnError = true }
        )
        failing.restartToApplyUpdate()
        #expect(!failing.isRestartingForUpdate)
        #expect(!terminatedOnError)
    }

    @Test func launchAfterExitWaitsForExitAndInvokesOpenWithBundlePath() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let marker = fx.root.appendingPathComponent("relaunch-args.txt")
        let tmpMarker = fx.root.appendingPathComponent("relaunch-args.txt.tmp")
        let fakeOpen = fx.root.appendingPathComponent("fake-open.sh")
        try Data("#!/bin/sh\nprintf '%s\\n' \"$@\" > \"\(tmpMarker.path)\" && mv \"\(tmpMarker.path)\" \"\(marker.path)\"\n".utf8).write(to: fakeOpen)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeOpen.path)

        // Spawn a short-lived child so kill -0 returns 0 once, then exits.
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["0.1"]
        try child.run()
        let childPID = child.processIdentifier

        let bundleURL = fx.root.appendingPathComponent("OpenMount.app")
        try AppUpdateMonitor.launchAfterExit(bundleURL: bundleURL, pid: childPID, openPath: fakeOpen.path)
        child.waitUntilExit()

        let deadline = Date().addingTimeInterval(15.0)
        while !FileManager.default.fileExists(atPath: marker.path) && Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let recorded = try String(contentsOf: marker, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        #expect(recorded == ["-n", bundleURL.path])
    }

    @MainActor
    @Test func instanceHandoffTerminatesSiblingsAndRespectsTimeout() async {
        // Self-only and already-terminated apps return 0 without calling terminate().
        let selfApp = FakeRunningApp(pid: 100)
        let alreadyGone = FakeRunningApp(pid: 101, terminated: true)
        let none = await AppInstanceHandoff.terminateOtherInstances(
            siblings: [selfApp, alreadyGone],
            currentPID: 100
        )
        #expect(none == 0)
        #expect(selfApp.terminateCalls == 0)
        #expect(alreadyGone.terminateCalls == 0)

        // Running sibling gets terminate() and transitions on poll.
        let controlled = FakeRunningApp(pid: 207)
        let flipper = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 40_000_000)
            controlled.isTerminated = true
        }
        let closed = await AppInstanceHandoff.terminateOtherInstances(
            siblings: [selfApp, controlled],
            currentPID: 100,
            timeout: 2.0,
            pollIntervalNanoseconds: 10_000_000
        )
        await flipper.value
        #expect(closed == 1)
        #expect(controlled.terminateCalls == 1)
        #expect(controlled.isTerminated)

        // Stubborn sibling that never terminates hits bounded timeout without hanging.
        let stubborn = FakeRunningApp(pid: 300, terminated: false)
        let start = Date()
        let targeted = await AppInstanceHandoff.terminateOtherInstances(
            siblings: [stubborn],
            currentPID: 100,
            timeout: 0.1,
            pollIntervalNanoseconds: 20_000_000
        )
        #expect(targeted == 1)
        #expect(stubborn.terminateCalls == 1)
        #expect(Date().timeIntervalSince(start) < 10.0)
    }
}
