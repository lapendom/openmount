// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Testing
import Foundation
#if canImport(OpenMount)
@testable import OpenMount
#endif

/// MountPhase lifecycle flags, MountEntry equality, and DriveRuntime
/// defaults: the per-drive lifecycle data shown in the menu bar.
@Suite
struct MountStateMoreTests {

    // MARK: MountPhase flags

    /// Every phase classifies exactly one way: busy only while a mount or
    /// unmount is in flight, mounted-like only for .mounted, failure only
    /// for .failed (regardless of the message).
    @Test(arguments: [
        (MountPhase.unmounted, false, false, false),
        (MountPhase.mounting, true, false, false),
        (MountPhase.mounted, false, true, false),
        (MountPhase.unmounting, true, false, false),
        (MountPhase.failed("disk error"), false, false, true),
    ])
    func phaseFlags(phase: MountPhase, busy: Bool, mountedLike: Bool, failure: Bool) {
        #expect(phase.isBusy == busy)
        #expect(phase.isMountedLike == mountedLike)
        #expect(phase.isFailure == failure)
    }

    @Test func failedPhasesWithDifferentMessagesAreUnequal() {
        // The payload is the user-facing message, so it participates in
        // equality: two different failures never collapse into one row.
        #expect(MountPhase.failed("timeout") != MountPhase.failed("busy"))
        #expect(MountPhase.failed("timeout") == MountPhase.failed("timeout"))
        #expect(MountPhase.failed("timeout") != .mounted)
    }

    // MARK: MountEntry

    @Test func mountEntryEqualityIsFieldWise() {
        let entry = MountEntry(source: "/dev/disk5s1 on", mountPoint: "/Volumes/Google Drive", fileSystem: "fuse-t")
        #expect(entry == MountEntry(source: "/dev/disk5s1 on", mountPoint: "/Volumes/Google Drive", fileSystem: "fuse-t"))
        #expect(entry != MountEntry(source: "/dev/disk6s1 on", mountPoint: "/Volumes/Google Drive", fileSystem: "fuse-t"))
        #expect(entry != MountEntry(source: "/dev/disk5s1 on", mountPoint: "/Volumes/Other", fileSystem: "fuse-t"))
        #expect(entry != MountEntry(source: "/dev/disk5s1 on", mountPoint: "/Volumes/Google Drive", fileSystem: "nfs"))
    }

    // MARK: DriveRuntime

    /// The default runtime state of a freshly registered drive: idle,
    /// nothing running, nothing cached, no tail, not adopted.
    @Test func driveRuntimeDefaults() {
        let runtime = DriveRuntime()
        #expect(runtime.phase == .unmounted)
        #expect(runtime.backend == nil)
        #expect(runtime.pid == nil)
        #expect(runtime.rcPort == nil)
        #expect(runtime.startedAt == nil)
        #expect(runtime.cacheBytes == nil)
        #expect(runtime.lastError == nil)
        #expect(runtime.logTail.isEmpty)
        #expect(!runtime.isExternal)
    }

    @Test func driveRuntimeStartsWithNoPendingUploads() {
        #expect(DriveRuntime().uploadsPending == nil)
    }

    @Test func driveRuntimeHoldsPerDriveRuntimeFacts() {
        let started = Date(timeIntervalSince1970: 1_760_000_000)
        var runtime = DriveRuntime()
        runtime.phase = .mounted
        runtime.backend = .nfs
        runtime.pid = 4321
        runtime.rcPort = 64702
        runtime.startedAt = started
        runtime.cacheBytes = 1_048_576
        runtime.lastError = "volume busy"
        runtime.logTail = ["NOTICE: NFS Server running at 127.0.0.1:64175"]
        runtime.isExternal = true

        #expect(runtime.phase == .mounted)
        #expect(runtime.backend == .nfs)
        #expect(runtime.pid == 4321)
        #expect(runtime.rcPort == 64702)
        #expect(runtime.startedAt == started)
        #expect(runtime.cacheBytes == 1_048_576)
        #expect(runtime.lastError == "volume busy")
        #expect(runtime.logTail == ["NOTICE: NFS Server running at 127.0.0.1:64175"])
        #expect(runtime.isExternal)
    }
}
