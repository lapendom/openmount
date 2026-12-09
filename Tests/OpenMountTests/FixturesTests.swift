// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Testing
import Foundation

#if canImport(OpenMount)
@testable import OpenMount
#endif

/// The fixture machinery itself: fake binaries execute for real through
/// Shell, stdout round trips, invocation logs record, and every path in
/// the injected table stays inside the temp root (hermeticity).
@Suite
struct FixturesTests {

    @Test func fakeRcloneExecutesAndLogsThroughRealShell() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let rclone = fx.fakeRclone(stdout: ["rclone v9.9.9-test", "NOTICE: line"], exitCode: 0)

        let outcome = try await Shell.run(rclone, ["version"], timeout: 10)

        #expect(outcome.succeeded)
        #expect(outcome.stdout.contains("rclone v9.9.9-test"))
        #expect(outcome.stdout.contains("NOTICE: line"))
        #expect(fx.rcloneCalls() == ["version"])
    }

    @Test func fakeRclonePropagatesExitCode() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let rclone = fx.fakeRclone(stdout: ["boom"], exitCode: 7)

        let outcome = try await Shell.run(rclone, ["config", "dump"], timeout: 10)

        #expect(outcome.exitCode == 7)
        #expect(!outcome.succeeded)
        #expect(fx.rcloneCalls() == ["config dump"])
    }

    @Test func fakeBinariesTableIsHermeticAndExecutable() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let binaries = fx.fakeBinaries(["diskutil": "#!/bin/bash\necho unmounted"])

        // Every path in the table points inside the temp root.
        let paths = [
            binaries.diskutil, binaries.umount, binaries.mount, binaries.pgrep,
            binaries.ps, binaries.xattr, binaries.unzip, binaries.osascript
        ] + binaries.brewSearchPaths + binaries.rcloneSearchPaths
        #expect(!paths.isEmpty)
        for path in paths {
            #expect(path.hasPrefix(fx.root.path))
        }
        #expect(binaries.environmentPath == "")

        // Scripted binaries actually run.
        let outcome = try await Shell.run(binaries.diskutil, ["unmount", "/tmp/x"], timeout: 10)
        #expect(outcome.stdout.contains("unmounted"))
    }
}
