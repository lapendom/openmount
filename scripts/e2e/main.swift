import Foundation
#if OPENMOUNT_GUI_E2E
import AppKit
import Darwin
#endif

// End-to-end exercise of the app's own mount pipeline against the real
// rclone binary on this machine. Compiled with the OpenMountCore sources
// (no test framework): see scripts/e2e.sh.

@MainActor
struct E2ERunner {
    static func run() async -> Int32 {
        var failures: [String] = []
        func check(_ condition: Bool, _ label: String) {
            print(condition ? "PASS: \(label)" : "FAIL: \(label)")
            if !condition { failures.append(label) }
        }

        let fm = FileManager.default
        let workRoot = fm.temporaryDirectory.appendingPathComponent("om-e2e-\(UUID().uuidString)", isDirectory: true)
        let appSupport = workRoot.appendingPathComponent("appsupport", isDirectory: true)
        let sourceDir = workRoot.appendingPathComponent("src", isDirectory: true)
        let mountPoint = workRoot.appendingPathComponent("mnt", isDirectory: true)
        do {
            try fm.createDirectory(at: appSupport, withIntermediateDirectories: true)
            try fm.createDirectory(at: sourceDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: mountPoint, withIntermediateDirectories: true)
            try "seed".data(using: .utf8)!.write(to: sourceDir.appendingPathComponent("seed.txt"))
        } catch {
            print("FAIL: test setup - \(error)")
            return 1
        }
        defer { try? fm.removeItem(at: workRoot) }

        // 1. Service graph, exactly as the app builds it.
        let store = ConfigStore(directory: appSupport)
        let dependencies = DependencyManager(directory: appSupport)
        let rclone = RcloneService(configURL: appSupport.appendingPathComponent("rclone.conf"))
        let mounts = MountManager(store: store, rclone: rclone, dependencies: dependencies)

        let managedRclone = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/OpenMount/bin/rclone")
        let preferred = ProcessInfo.processInfo.environment["OPENMOUNT_TEST_RCLONE"]
            ?? (fm.isExecutableFile(atPath: managedRclone.path) ? managedRclone.path : nil)
        await dependencies.refresh(preferredRclonePath: preferred)
        await rclone.updateBinary(dependencies.rcloneURL)
        check(dependencies.rcloneState.isOK, "rclone detected (\(String(describing: dependencies.rcloneURL?.path)))")

        // 2. Remote creation through the app's config CRUD path.
        do {
            try await rclone.configCreate(name: "e2esrc", type: "alias", parameters: ["remote": sourceDir.path])
        } catch {
            print("FAIL: config create - \(error.localizedDescription)")
            return 1
        }

        // 3. Drive model + mount through the app's MountManager.
        var drive = CloudDrive(name: "E2E Drive", remoteName: "e2esrc", provider: .s3, mountPath: mountPoint.path)
        drive.mountAtLogin = false
        store.upsert(drive)
        await mounts.mount(drive)

        guard mounts.phase(for: drive.id) == .mounted else {
            print("FAIL: drive reaches mounted phase (\(mounts.phase(for: drive.id)))")
            print(mounts.runtime(for: drive.id).logTail.suffix(10).joined(separator: "\n"))
            return 1
        }
        check(true, "drive reaches .mounted phase")

        let runtime = mounts.runtime(for: drive.id)
        check(runtime.rcPort != nil, "rc port parsed from mount log (got \(String(describing: runtime.rcPort)))")
        check(runtime.backend == .nfs, "backend resolved to nfs")
        if let pid = runtime.pid {
            check(Shell.processAlive(pid: pid), "rclone process alive while mounted (pid \(pid))")
        }

        // 4. Read + write through the mounted volume.
        let seeded = mountPoint.appendingPathComponent("seed.txt")
        check(fm.fileExists(atPath: seeded.path), "existing file visible through the mount")

        let written = mountPoint.appendingPathComponent("written-by-e2e.txt")
        let wrote = (try? "hello from e2e".data(using: .utf8)!.write(to: written)) != nil
        check(wrote, "file write through the mount accepted")
        if wrote {
            // VFS write-back default is 5 s.
            let flushDeadline = Date().addingTimeInterval(20)
            var propagated = false
            while Date() < flushDeadline {
                if fm.fileExists(atPath: sourceDir.appendingPathComponent("written-by-e2e.txt").path) {
                    propagated = true
                    break
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            check(propagated, "written file flushed to the underlying storage")
        }

        // Exercise favorites, targeted refresh and direct backend batch verification.
        do {
            let folderName = "sample data"
            let sourceFolder = sourceDir.appendingPathComponent(folderName, isDirectory: true)
            let mountedFolder = mountPoint.appendingPathComponent(folderName, isDirectory: true)
            try fm.createDirectory(at: sourceFolder, withIntermediateDirectories: true)
            let selectionName = "Finder selection.txt"
            try Data("selection".utf8).write(to: sourceFolder.appendingPathComponent(selectionName))
            try await mounts.refreshFolder(mountPoint, on: drive)
            _ = try fm.contentsOfDirectory(atPath: mountedFolder.path)
            try Data("first".utf8).write(to: sourceFolder.appendingPathComponent("remote-only.txt"))
            try await mounts.refreshFinderSelection([mountedFolder.appendingPathComponent(selectionName)])
            let refreshStarted = Date()
            var refreshed = false
            // macOS also caches NFS directory attributes independently of rclone.
            while Date().timeIntervalSince(refreshStarted) < 65 {
                if try fm.contentsOfDirectory(atPath: mountedFolder.path).contains("remote-only.txt") {
                    refreshed = true
                    break
                }
                try await Task.sleep(nanoseconds: 500_000_000)
            }
            let refreshSeconds = Date().timeIntervalSince(refreshStarted)
            check(refreshed, "Finder file selection refreshes the containing directory (\(Int(refreshSeconds)) s)")
            do {
                try await mounts.refreshFinderSelection([sourceFolder])
                check(false, "Finder refresh rejects a folder outside OpenMount drives")
            } catch RcloneError.unexpectedMountState {
                check(true, "Finder refresh rejects a folder outside OpenMount drives")
            }

            let saved = try store.updateDrive(drive.id) { $0.favoriteFolders.append(folderName) }
            let reloaded = ConfigStore(directory: appSupport)
            reloaded.load()
            check(reloaded.drive(id: drive.id)?.favoriteFolders == [folderName], "favorite survives config reload")
            check(saved.folderURL(relativePath: folderName)?.path == mountedFolder.path, "favorite points inside the mounted drive")

            let batchFolder = workRoot.appendingPathComponent("local-batch")
            try fm.createDirectory(at: batchFolder, withIntermediateDirectories: true)
            try Data("changed size".utf8).write(to: batchFolder.appendingPathComponent("remote-only.txt"))
            let names = ["not there.txt", "two\nlines.txt"]
            for name in names {
                try Data("from local".utf8).write(to: batchFolder.appendingPathComponent(name))
            }
            let remote = "e2esrc:\(folderName)"
            let report = try await rclone.auditBatch(local: batchFolder, remote: remote)
            check(report.missing.map(\.path) == ["not there.txt", "two␊lines.txt"],
                  "batch comparison finds both missing files using rclone’s canonical path encoding")
            check(report.mismatched.map(\.path) == ["remote-only.txt"], "batch comparison reports size conflict")
            // A destination that appears after the comparison must survive.
            let destination = sourceFolder.appendingPathComponent(names[0])
            try Data("arrived concurrently".utf8).write(to: destination)
            try await rclone.uploadMissing(report.missing, from: batchFolder, to: remote)
            check(try String(contentsOf: destination, encoding: .utf8) == "arrived concurrently", "batch upload skips a file added after the comparison")
            check(try String(contentsOf: sourceFolder.appendingPathComponent(names[1]), encoding: .utf8) == "from local",
                  "batch upload preserves newline file names")
            check(try String(contentsOf: sourceFolder.appendingPathComponent("remote-only.txt"), encoding: .utf8) == "first",
                  "batch upload preserves the conflicting remote file")
            // Exercise the bulk path as well as the newline fallback.
            let bulkName = "# 演示 bulk.txt"
            try Data("bulk".utf8).write(to: batchFolder.appendingPathComponent(bulkName))
            let followup = try await rclone.auditBatch(local: batchFolder, remote: remote)
            try await rclone.uploadMissing(followup.missing, from: batchFolder, to: remote)
            check(try String(contentsOf: sourceFolder.appendingPathComponent(bulkName), encoding: .utf8) == "bulk",
                  "batched raw manifest preserves names with spaces, Unicode and a leading hash")
            // A replay of the previous selection must still skip existing files.
            try Data("changed locally".utf8).write(to: batchFolder.appendingPathComponent(bulkName))
            try Data("changed locally".utf8).write(to: batchFolder.appendingPathComponent(names[1]))
            try await rclone.uploadMissing(followup.missing + report.missing, from: batchFolder, to: remote)
            let bulkAfterReplay = try String(contentsOf: sourceFolder.appendingPathComponent(bulkName), encoding: .utf8)
            let newlineAfterReplay = try String(contentsOf: sourceFolder.appendingPathComponent(names[1]), encoding: .utf8)
            check(bulkAfterReplay == "bulk" && newlineAfterReplay == "from local",
                  "replaying a batch leaves both bulk and newline-named destination files intact")
        } catch {
            check(false, "favorites, targeted refresh and batch comparison: \(error.localizedDescription)")
        }

        // 4b. Adoption regression (gate cycle 2): a SECOND manager sharing
        // the same store/rclone must adopt our live mount via pgrep
        // signature matching: .mounted, external, same pid.
        let adopter = MountManager(store: store, rclone: rclone, dependencies: dependencies)
        await adopter.reconcileAtLaunch()
        let adopted = adopter.runtime(for: drive.id)
        check(adopted.phase == .mounted, "second manager adopts the live mount")
        check(adopted.isExternal, "adopted mount is marked external")
        check(adopted.pid == runtime.pid, "adopted pid matches the live rclone pid")
        check(adopter.canRefreshFolders(drive), "adopted drive can use authenticated RC")
        let adoptedStats = await adopter.activeClient(for: drive.id)?.stats()
        check(adoptedStats?.diskCache != nil, "adopted RC credentials authenticate")

        // 5. Busy-unmount regression (gate finding F1): a held-open file must
        // keep the drive .mounted with a warning, never kill rclone.
        let heldPath = mountPoint.appendingPathComponent("held-open.txt")
        FileManager.default.createFile(atPath: heldPath.path, contents: Data("held".utf8))
        let heldFile: FileHandle? = try? FileHandle(forWritingTo: heldPath)
        await mounts.unmount(drive)
        check(mounts.phase(for: drive.id) == .mounted, "busy unmount keeps the .mounted phase")
        check(mounts.runtime(for: drive.id).lastError != nil, "busy unmount surfaces a warning (lastError)")
        if let pid = runtime.pid {
            check(Shell.processAlive(pid: pid), "rclone stays alive after a busy (failed) unmount")
        }
        let busyMountStillThere = await rclone.isMounted(path: mountPoint.path)
        check(busyMountStillThere, "the volume itself stays mounted while busy")
        try? heldFile?.close()

        // 6. Observe queued writes, cancel a scheduled eject, then drain and eject.
        let queuedURL = mountPoint.appendingPathComponent("drain-before-eject.txt")
        if (try? Data("drain".utf8).write(to: queuedURL)) != nil {
            let queue = try? await mounts.uploadQueue(for: drive)
            check(queue?.contains { $0.name == "drain-before-eject.txt" } == true,
                  "real rclone queue reports a closed file waiting for upload")
        }
        let canceledEject = mounts.requestEject(drive)
        mounts.cancelEject(drive)
        let canceledResult = await canceledEject?.value
        check(canceledResult == false && mounts.phase(for: drive.id) == .mounted, "canceling a scheduled eject keeps the mount")
        let savedEject = mounts.requestEject(drive)
        let ejected = await savedEject?.value
        check(ejected == true && fm.fileExists(atPath: sourceDir.appendingPathComponent("drain-before-eject.txt").path),
              "safe eject waits for pending file to reach the backend")
        let unmountDeadline = Date().addingTimeInterval(20)
        while Date() < unmountDeadline && mounts.phase(for: drive.id) == .unmounting {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        check(mounts.phase(for: drive.id) == .unmounted, "drive returns to .unmounted phase")

        let tableStillHasMount = await rclone.isMounted(path: mountPoint.path)
        check(!tableStillHasMount, "mount table entry gone after unmount")

        if let pid = runtime.pid {
            let exitDeadline = Date().addingTimeInterval(10)
            var alive = true
            while Date() < exitDeadline {
                if !Shell.processAlive(pid: pid) { alive = false; break }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            check(!alive, "rclone process exited by itself after unmount")
        }

        // Change a legacy connected drive in place and verify remount preserves its ID.
        if mounts.phase(for: drive.id) == .unmounted {
            await mounts.mount(drive)
            var updated = drive
            updated.readOnly = true
            updated.vfs.dirCacheTimeMinutes = 1
            do {
                let applied = try await mounts.applyMountOptions(updated)
                let stored = store.drive(id: drive.id)
                check(applied && mounts.phase(for: drive.id) == .mounted, "applying mount options ejects and remounts the drive")
                check(stored?.id == drive.id && stored?.vfs.dirCacheTimeMinutes == 1 && stored?.readOnly == true,
                      "edited settings persist on the same drive")
                check(stored?.favoriteFolders == ["sample data"], "editing settings preserves favorites")
                let denied = (try? Data("do not write".utf8).write(to: mountPoint.appendingPathComponent("forbidden.txt"))) == nil
                check(denied, "remounted read-only drive rejects writes")
                if let stored { await mounts.unmount(stored) }
            } catch {
                check(false, "apply options and remount: \(error.localizedDescription)")
            }
        }

        // 7. Foreign-volume regression (gate finding, round 2): a volume the
        // app does not own occupies the drive's mount path. mount() must
        // fail cleanly and NEVER unmount the foreign volume.
        try? fm.createDirectory(atPath: mountPoint.path, withIntermediateDirectories: true)
        let foreignSource = workRoot.appendingPathComponent("foreign-src", isDirectory: true)
        try? fm.createDirectory(at: foreignSource, withIntermediateDirectories: true)
        let foreign: LiveProcess?
        do {
            let binary = dependencies.rcloneURL ?? URL(fileURLWithPath: "/usr/local/bin/rclone")
            foreign = try LiveProcess(
                program: binary,
                arguments: ["nfsmount", foreignSource.path, mountPoint.path, "--vfs-cache-mode", "full"]
            ) { _ in }
        } catch {
            foreign = nil
        }
        if let foreign {
            let foreignReady = Date().addingTimeInterval(15)
            var foreignMounted = false
            while Date() < foreignReady {
                if await rclone.isMounted(path: mountPoint.path) {
                    foreignMounted = true
                    break
                }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            check(foreignMounted, "foreign volume mounted at the drive's path (test setup)")

            await mounts.mount(drive)
            if case .failed = mounts.phase(for: drive.id) {
                check(true, "mount against an occupied path fails cleanly")
            } else {
                check(false, "mount against an occupied path must fail (got \(mounts.phase(for: drive.id)))")
            }
            let foreignStillMounted = await rclone.isMounted(path: mountPoint.path)
            check(foreignStillMounted, "the foreign volume was NOT unmounted by the failed mount")
            check(foreign.isRunning, "the foreign rclone process was NOT killed by the failed mount")

            // 8. Reconciliation regression (gate cycle 2): a foreign volume
            // at a drive's path must NOT be adopted; reconcileAtLaunch has
            // to report the drive as failed with no pid and no external flag.
            await mounts.reconcileAtLaunch()
            let reconciled = mounts.runtime(for: drive.id)
            if case .failed = reconciled.phase {
                check(true, "reconcile reports a foreign occupant as failed")
            } else {
                check(false, "reconcile must not adopt a foreign volume (got \(reconciled.phase))")
            }
            check(reconciled.pid == nil, "reconciled foreign-occupied drive has no pid")
            check(!reconciled.isExternal, "reconciled foreign-occupied drive is not external")

            _ = try? await rclone.unmountVolume(at: mountPoint.path, force: true)
            _ = await foreign.exitStatus(timeout: 10)
        } else {
            check(false, "foreign mount test setup failed")
        }

        // 9. Shared-remote multi-account regression: two encrypted drives
        // on ONE account remote (a second alias, so the section-3 drive
        // does not count as a third sharer), each with its own crypt
        // overlay. Removing one drive must keep the other drive mounted
        // and its overlay intact; removing the last drive deletes the
        // remote.
        do {
            try await rclone.configCreate(name: "e2esrc2", type: "alias", parameters: ["remote": sourceDir.path])

            let mountA = workRoot.appendingPathComponent("mnt-a", isDirectory: true)
            let mountB = workRoot.appendingPathComponent("mnt-b", isDirectory: true)
            try fm.createDirectory(at: mountA, withIntermediateDirectories: true)
            try fm.createDirectory(at: mountB, withIntermediateDirectories: true)

            // Interleave allocation with upserts exactly like the wizard:
            // each save allocates against the names taken so far.
            let cryptAName = store.uniqueCryptRemoteName(remoteName: "e2esrc2")
            let passwordA = try await rclone.obscure("e2e-password-a")
            try await rclone.configCreate(name: cryptAName, type: "crypt", parameters: [
                "remote": "e2esrc2:", "filename_encryption": "standard",
                "directory_name_encryption": "true", "password": passwordA,
            ], obscure: true)
            var driveA = CloudDrive(name: "E2E Shared A", remoteName: "e2esrc2", provider: .s3, mountPath: mountA.path)
            driveA.crypt = CryptSettings()
            driveA.cryptSectionName = cryptAName
            driveA.mountAtLogin = false
            driveA.vfs.cacheMode = .writes
            store.upsert(driveA)

            let cryptBName = store.uniqueCryptRemoteName(remoteName: "e2esrc2")
            let passwordB = try await rclone.obscure("e2e-password-b")
            try await rclone.configCreate(name: cryptBName, type: "crypt", parameters: [
                "remote": "e2esrc2:", "filename_encryption": "standard",
                "directory_name_encryption": "true", "password": passwordB,
            ], obscure: true)
            var driveB = CloudDrive(name: "E2E Shared B", remoteName: "e2esrc2", provider: .s3, mountPath: mountB.path)
            driveB.crypt = CryptSettings()
            driveB.cryptSectionName = cryptBName
            driveB.mountAtLogin = false
            driveB.vfs.cacheMode = .writes
            store.upsert(driveB)

            check(cryptAName != cryptBName, "crypt overlay allocation is unique per drive (got \(cryptAName), \(cryptBName))")

            await mounts.mount(driveA)
            await mounts.mount(driveB)
            let sharedDeadline = Date().addingTimeInterval(35)
            while Date() < sharedDeadline
                && (mounts.phase(for: driveA.id) != .mounted || mounts.phase(for: driveB.id) != .mounted) {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            check(mounts.phase(for: driveA.id) == .mounted, "shared-remote drive A mounts through its own crypt overlay")
            check(mounts.phase(for: driveB.id) == .mounted, "shared-remote drive B mounts through its own crypt overlay")

            try await mounts.deleteDrive(driveB)
            let dumpAfterB = (try? await rclone.configDump()) ?? [:]
            check(dumpAfterB["e2esrc2"] != nil, "removing one shared drive keeps the account remote")
            check(dumpAfterB[cryptAName] != nil, "the surviving drive's crypt overlay is intact")
            check(dumpAfterB[cryptBName] == nil, "the removed drive's crypt overlay is deleted")
            check(mounts.phase(for: driveA.id) == .mounted, "the surviving shared drive stays mounted after the other is removed")

            try await mounts.deleteDrive(driveA)
            let dumpAfterA = (try? await rclone.configDump()) ?? [:]
            check(dumpAfterA["e2esrc2"] == nil, "removing the last drive deletes the account remote")
            check(dumpAfterA[cryptAName] == nil, "removing the last drive deletes its crypt overlay")
        } catch {
            check(false, "shared-remote section failed: \(error.localizedDescription)")
        }

        // 10. Legacy-config regression (manual gate M7): a v0.1.0-shaped
        // crypt drive (crypt enabled, NO stored cryptSectionName) mounts
        // through the DERIVED remoteName + "_crypt" overlay, proving old
        // configs still work after the multi-account changes.
        do {
            try await rclone.configCreate(name: "e2esrc3", type: "alias", parameters: ["remote": sourceDir.path])
            let mountC = workRoot.appendingPathComponent("mnt-c", isDirectory: true)
            try fm.createDirectory(at: mountC, withIntermediateDirectories: true)

            let legacyOverlay = "e2esrc3_crypt"
            let password = try await rclone.obscure("e2e-legacy-password")
            try await rclone.configCreate(name: legacyOverlay, type: "crypt", parameters: [
                "remote": "e2esrc3:", "filename_encryption": "standard",
                "directory_name_encryption": "true", "password": password,
            ], obscure: true)

            var legacy = CloudDrive(name: "E2E Legacy", remoteName: "e2esrc3", provider: .s3, mountPath: mountC.path)
            legacy.crypt = CryptSettings()
            // No cryptSectionName: the v0.1.0 shape.
            legacy.mountAtLogin = false
            legacy.vfs.cacheMode = .writes
            store.upsert(legacy)
            check(legacy.cryptRemoteName == legacyOverlay, "legacy drive derives the v0.1.0 overlay name")

            await mounts.mount(legacy)
            let legacyDeadline = Date().addingTimeInterval(35)
            while Date() < legacyDeadline && mounts.phase(for: legacy.id) != .mounted {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            check(mounts.phase(for: legacy.id) == .mounted, "v0.1.0-style crypt drive mounts via the derived overlay")

            try await mounts.deleteDrive(legacy)
            let dumpAfterLegacy = (try? await rclone.configDump()) ?? [:]
            check(dumpAfterLegacy[legacyOverlay] == nil, "legacy overlay deleted with its drive")
            check(dumpAfterLegacy["e2esrc3"] == nil, "legacy base remote deleted (last user)")
        } catch {
            check(false, "legacy-config section failed: \(error.localizedDescription)")
        }

        // 11. Subfolder + per-drive cache regression: a drive mounting a
        // subfolder of a remote sees ONLY that folder's contents, and
        // each mount owns a private VFS cache directory (no sharing
        // between drives on one remote section).
        do {
            try await rclone.configCreate(name: "e2esrc4", type: "alias", parameters: ["remote": sourceDir.path])
            let subDir = sourceDir.appendingPathComponent("sub", isDirectory: true)
            try fm.createDirectory(at: subDir, withIntermediateDirectories: true)
            try "only-in-sub".data(using: .utf8)!.write(to: subDir.appendingPathComponent("only-in-sub.txt"))
            let mountD = workRoot.appendingPathComponent("mnt-d", isDirectory: true)
            try fm.createDirectory(at: mountD, withIntermediateDirectories: true)

            var subDrive = CloudDrive(name: "E2E Subfolder", remoteName: "e2esrc4", provider: .s3, mountPath: mountD.path)
            subDrive.remotePath = "sub"
            subDrive.mountAtLogin = false
            subDrive.vfs.cacheMode = .writes
            store.upsert(subDrive)
            check(subDrive.mountedRemote == "e2esrc4:sub", "subfolder drive mounts the remote path")

            await mounts.mount(subDrive)
            let subDeadline = Date().addingTimeInterval(35)
            while Date() < subDeadline && mounts.phase(for: subDrive.id) != .mounted {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            check(mounts.phase(for: subDrive.id) == .mounted, "subfolder drive mounts")
            check(fm.fileExists(atPath: mountD.appendingPathComponent("only-in-sub.txt").path), "the subfolder's file is visible through the mount")
            check(!fm.fileExists(atPath: mountD.appendingPathComponent("seed.txt").path), "the parent folder's files stay invisible")

            let cacheDir = appSupport.appendingPathComponent("cache/\(subDrive.id.uuidString)")
            check(fm.fileExists(atPath: cacheDir.path), "the drive's private VFS cache directory exists")

            try await mounts.deleteDrive(subDrive)
            check(!fm.fileExists(atPath: cacheDir.path), "the private cache directory dies with the drive")
            let dumpAfterSub = (try? await rclone.configDump()) ?? [:]
            check(dumpAfterSub["e2esrc4"] == nil, "subfolder drive removal deletes its remote (last user)")
        } catch {
            check(false, "subfolder section failed: \(error.localizedDescription)")
        }

        // 12. Re-auth contract + crypt-over-subpath: `rclone config
        // update` stores exactly the passed keys while the section's
        // other keys (type) survive; and a crypt overlay wrapping
        // remote:subpath mounts only that folder's contents.
        do {
            let subDir = sourceDir.appendingPathComponent("sub", isDirectory: true)
            // Update contract on a dedicated throwaway section.
            try await rclone.configCreate(name: "e2esrc6", type: "alias", parameters: ["remote": sourceDir.path])
            try await rclone.configUpdate(name: "e2esrc6", parameters: ["remote": subDir.path])
            let dumpUpdated = (try? await rclone.configDump()) ?? [:]
            check(dumpUpdated["e2esrc6"]?["remote"] == subDir.path, "config update stores the passed value")
            check(dumpUpdated["e2esrc6"]?["type"] == "alias", "config update keeps the section's other keys")
            // And the constraint that forces reauthorization to CREATE a
            // missing section instead of updating it (wiped configs must
            // be repairable through Fix sign-in).
            do {
                try await rclone.configUpdate(name: "never-created-section", parameters: ["token": "t"])
                check(false, "config update on a missing section must fail")
            } catch {
                check(true, "config update on a missing section fails (Fix sign-in must create it)")
            }

            // Crypt overlay over a subpath of a parent-pointing alias.
            try await rclone.configCreate(name: "e2esrc5", type: "alias", parameters: ["remote": sourceDir.path])
            let overlayName = "e2esrc5_crypt"
            let password = try await rclone.obscure("e2e-sub-crypt")
            try await rclone.configCreate(name: overlayName, type: "crypt", parameters: [
                "remote": "e2esrc5:sub", "filename_encryption": "off",
                "directory_name_encryption": "false", "password": password,
            ], obscure: true)

            let mountE = workRoot.appendingPathComponent("mnt-e", isDirectory: true)
            try fm.createDirectory(at: mountE, withIntermediateDirectories: true)

            // Seed a file THROUGH the overlay: crypt writes .bin-suffixed
            // encrypted files and skips clear-named ones by design.
            let cryptSeed = workRoot.appendingPathComponent("crypt-seed.txt")
            try "crypt-seed-data".data(using: .utf8)!.write(to: cryptSeed)
            let binary = dependencies.rcloneURL ?? URL(fileURLWithPath: "/usr/local/bin/rclone")
            let copyOutcome = try await Shell.run(
                binary,
                ["--config", rclone.configURL.path, "copyto", cryptSeed.path, "\(overlayName):seeded.txt"],
                timeout: 30
            )
            check(copyOutcome.succeeded, "seeding a file through the crypt overlay (copyto)")

            var cryptSubDrive = CloudDrive(name: "E2E Crypt Sub", remoteName: "e2esrc5", provider: .s3, mountPath: mountE.path)
            cryptSubDrive.crypt = CryptSettings(filenameEncryption: .off, directoryNameEncryption: false)
            cryptSubDrive.remotePath = "sub"
            cryptSubDrive.mountAtLogin = false
            cryptSubDrive.vfs.cacheMode = .writes
            store.upsert(cryptSubDrive)
            check(cryptSubDrive.mountedRemote == "\(overlayName):", "crypt subfolder drive mounts the overlay (path inside it)")

            await mounts.mount(cryptSubDrive)
            let cryptSubDeadline = Date().addingTimeInterval(35)
            while Date() < cryptSubDeadline && mounts.phase(for: cryptSubDrive.id) != .mounted {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            check(mounts.phase(for: cryptSubDrive.id) == .mounted, "crypt overlay over a subpath mounts")
            check(fm.fileExists(atPath: mountE.appendingPathComponent("seeded.txt").path), "the crypt overlay exposes the subfolder's file under its decrypted name")
            let roundTrip = (try? String(contentsOf: mountE.appendingPathComponent("seeded.txt"), encoding: .utf8)) ?? nil
            check(roundTrip == "crypt-seed-data", "crypt round trip through the mount reads the original content")
            check(!fm.fileExists(atPath: mountE.appendingPathComponent("seed.txt").path), "the parent folder's files stay invisible through the crypt overlay")
            check(!fm.fileExists(atPath: mountE.appendingPathComponent("only-in-sub.txt").path), "clear-named files in the crypt folder are skipped (rclone crypt semantics)")

            try await mounts.deleteDrive(cryptSubDrive)
            try? await rclone.configDelete(name: "e2esrc6")
        } catch {
            check(false, "re-auth contract section failed: \(error.localizedDescription)")
        }

        print(failures.isEmpty ? "E2E: ALL CHECKS PASSED" : "E2E: \(failures.count) CHECK(S) FAILED")
        return failures.isEmpty ? 0 : 1
    }
}

#if OPENMOUNT_GUI_E2E
@MainActor
final class TestAppDelegate: NSObject, NSApplicationDelegate {
    private let label = NSTextField(labelWithString: "Running isolated OpenMount tests…")
    private var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let report = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("native-e2e.log")
        guard let stream = freopen(report.path, "w", stdout) else {
            NSAlert(error: CocoaError(.fileWriteUnknown)).runModal()
            NSApp.terminate(nil)
            return
        }
        setlinebuf(stream)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 140),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "OpenMount Integration Tests"
        label.frame = NSRect(x: 20, y: 52, width: 460, height: 35)
        window.contentView?.addSubview(label)
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window
        Task {
            let result = await E2ERunner.run()
            print("OPENMOUNT_E2E_EXIT=\(result)")
            label.stringValue = result == 0 ? "Integration tests passed." : "Integration failed. See native-e2e.log."
            let done = NSButton(title: "Close Tests", target: NSApp, action: #selector(NSApplication.terminate(_:)))
            done.frame = NSRect(x: 20, y: 17, width: 115, height: 25)
            window.contentView?.addSubview(done)
        }
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = TestAppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)
    withExtendedLifetime(delegate) { app.run() }
}
#else
let e2eExitCode = await E2ERunner.run()
exit(e2eExitCode)
#endif
