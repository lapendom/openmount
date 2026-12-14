// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Foundation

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

        /// Resolves the real rclone binary for sections that spawn
        /// stand-alone rclone processes: the RCLONE env (e2e.sh
        /// exports its own resolution), then the dependency
        /// manager's detection, then the well-known Homebrew paths
        /// (/opt/homebrew first - Apple Silicon machines have no
        /// /usr/local/bin/rclone). Mirrors e2e.sh's ladder so the
        /// harness never silently falls back to a path that does not
        /// exist on this machine.
        func e2eRcloneURL(_ dependencies: DependencyManager) -> URL {
            let env = ProcessInfo.processInfo.environment
            if let rclone = env["RCLONE"], !rclone.isEmpty {
                let url = URL(fileURLWithPath: rclone)
                if FileManager.default.isExecutableFile(atPath: url.path) { return url }
            }
            if let detected = dependencies.rcloneURL { return detected }
            for candidate in ["/opt/homebrew/bin/rclone", "/usr/local/bin/rclone"] {
                let url = URL(fileURLWithPath: candidate)
                if FileManager.default.isExecutableFile(atPath: url.path) { return url }
            }
            return URL(fileURLWithPath: "/usr/local/bin/rclone")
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

        await dependencies.refresh()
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

        let mountDeadline = Date().addingTimeInterval(35)
        while Date() < mountDeadline && mounts.phase(for: drive.id) != .mounted {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        check(mounts.phase(for: drive.id) == .mounted, "drive reaches .mounted phase")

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

        // 4b. Adoption regression (gate cycle 2): a SECOND manager sharing
        // the same store/rclone must adopt our live mount via pgrep
        // signature matching: .mounted, external, same pid.
        let adopter = MountManager(store: store, rclone: rclone, dependencies: dependencies)
        await adopter.reconcileAtLaunch()
        let adopted = adopter.runtime(for: drive.id)
        check(adopted.phase == .mounted, "second manager adopts the live mount")
        check(adopted.isExternal, "adopted mount is marked external")
        check(adopted.pid == runtime.pid, "adopted pid matches the live rclone pid")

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

        // 6. Unmount through the app's safe order, with a write still
        // pending: the safe-unmount drain (issue #10 2b) plus rclone's own
        // shutdown flush must carry the file to the underlying storage,
        // and the unmount must complete rather than hang.
        let drainFile = mountPoint.appendingPathComponent("pending-through-unmount.txt")
        try? Data("pending through unmount".utf8).write(to: drainFile)
        await mounts.unmount(drive)
        let unmountDeadline = Date().addingTimeInterval(45)
        while Date() < unmountDeadline && mounts.phase(for: drive.id) == .unmounting {
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        check(mounts.phase(for: drive.id) == .unmounted, "drive returns to .unmounted phase")
        check(
            fm.fileExists(atPath: sourceDir.appendingPathComponent("pending-through-unmount.txt").path),
            "file written just before unmount still reaches the remote (safe unmount)"
        )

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

        // 7. Foreign-volume regression (gate finding, round 2): a volume the
        // app does not own occupies the drive's mount path. mount() must
        // fail cleanly and NEVER unmount the foreign volume.
        try? fm.createDirectory(atPath: mountPoint.path, withIntermediateDirectories: true)
        let foreignSource = workRoot.appendingPathComponent("foreign-src", isDirectory: true)
        try? fm.createDirectory(at: foreignSource, withIntermediateDirectories: true)
        let foreign: LiveProcess?
        do {
            let binary = e2eRcloneURL(dependencies)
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
            let passwordA = "e2e-password-a"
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
            let passwordB = "e2e-password-b"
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
            let password = "e2e-legacy-password"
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
            let password = "e2e-sub-crypt"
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
            let binary = e2eRcloneURL(dependencies)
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

            // D9 regression: the overlay section is REBUILT from live
            // parameters (test with password A, then B -> dump shows B).
            let rebuildOverlay = "e2esrc5_crypt"
            // Pass RAW passwords with obscure:true - the same pattern
            // the wizard uses (PR #45): rclone encodes server-side over
            // the authenticated RC transport, deterministically, so
            // comparing the DUMP across rebuilds is the honest check
            // that the parameters were replaced.
            try await rclone.configCreate(name: rebuildOverlay, type: "crypt", parameters: [
                "remote": "e2esrc5:sub", "filename_encryption": "off",
                "directory_name_encryption": "false", "password": "rebuild-raw-A",
            ], obscure: true)
            let dumpAfterA = ((try? await rclone.configDump()) ?? [:])[rebuildOverlay]?["password"]
            try await rclone.configDelete(name: rebuildOverlay)
            try await rclone.configCreate(name: rebuildOverlay, type: "crypt", parameters: [
                "remote": "e2esrc5:sub", "filename_encryption": "off",
                "directory_name_encryption": "false", "password": "rebuild-raw-B",
            ], obscure: true)
            let dumpAfterB = ((try? await rclone.configDump()) ?? [:])[rebuildOverlay]?["password"]
            check(dumpAfterA != nil && dumpAfterB != nil && dumpAfterA != dumpAfterB,
                  "overlay rebuild carries the NEW parameters (not the cached A)")
        } catch {
            check(false, "re-auth contract section failed: \(error.localizedDescription)")
        }

        // 13. D1 regression: a mount failure must carry the REAL rclone
        // cause in the drive row, not a cause-less generic message. A
        // drive referencing a missing section dies instantly with
        // rclone's CRITICAL line in its log file.
        do {
            let mountF = workRoot.appendingPathComponent("mnt-f", isDirectory: true)
            try fm.createDirectory(at: mountF, withIntermediateDirectories: true)
            let ghostDrive = CloudDrive(name: "E2E Ghost", remoteName: "never-created-section", provider: .s3, mountPath: mountF.path)
            store.upsert(ghostDrive)
            await mounts.mount(ghostDrive)
            let ghostDeadline = Date().addingTimeInterval(35)
            while Date() < ghostDeadline && mounts.phase(for: ghostDrive.id) == .mounting {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            var causeMessage = ""
            if case .failed(let message) = mounts.phase(for: ghostDrive.id) {
                causeMessage = message
            }
            check(causeMessage.contains("section") || causeMessage.contains("file system"),
                  "mount failure message carries the rclone cause (got: \(causeMessage.prefix(120)))")
            store.remove(driveID: ghostDrive.id)
        } catch {
            check(false, "D1 section failed: \(error.localizedDescription)")
        }

        // 14. U1 regression: mounting a drive at a sibling's live mount
        // path fails with a message that NAMES the sibling drive (the
        // user can fix their settings), never the generic
        // relaunch/eject guidance for foreign volumes.
        do {
            try await rclone.configCreate(name: "e2esrc8", type: "alias", parameters: ["remote": sourceDir.path])
            try await rclone.configCreate(name: "e2esrc9", type: "alias", parameters: ["remote": sourceDir.path])
            let mountG = workRoot.appendingPathComponent("mnt-g", isDirectory: true)
            try fm.createDirectory(at: mountG, withIntermediateDirectories: true)

            var owner = CloudDrive(name: "E2E Owner", remoteName: "e2esrc8", provider: .s3, mountPath: mountG.path)
            owner.mountAtLogin = false
            owner.vfs.cacheMode = .writes
            store.upsert(owner)
            await mounts.mount(owner)
            let ownerDeadline = Date().addingTimeInterval(35)
            while Date() < ownerDeadline && mounts.phase(for: owner.id) != .mounted {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            check(mounts.phase(for: owner.id) == .mounted, "owner drive mounts (test setup)")

            let dup = CloudDrive(name: "E2E Dup", remoteName: "e2esrc9", provider: .s3, mountPath: mountG.path)
            store.upsert(dup)
            await mounts.mount(dup)
            if case .failed(let message) = mounts.phase(for: dup.id) {
                check(message.contains("E2E Owner") && message.contains("already mounts"),
                      "duplicate-path mount error names the occupying drive (got: \(message.prefix(120)))")
            } else {
                check(false, "duplicate-path mount must fail")
            }
            check(mounts.phase(for: owner.id) == .mounted, "the owner drive stays mounted")

            store.remove(driveID: dup.id)
            try await mounts.deleteDrive(owner)
            try? await rclone.configDelete(name: "e2esrc9")
        } catch {
            check(false, "U1 section failed: \(error.localizedDescription)")
        }

        // 15. D2 regression: SIGKILL the mount's rclone (worst-case stale
        // NFS entry), delete the drive, and the mount table MUST be clean
        // afterwards (the diskutil -> umount -f ladder), or deleteDrive
        // must REFUSE with the stale-mount message - never silently
        // leave the entry that blocks the next same-name add.
        do {
            try await rclone.configCreate(name: "e2esrc10", type: "alias", parameters: ["remote": sourceDir.path])
            let mountH = workRoot.appendingPathComponent("mnt-h", isDirectory: true)
            try fm.createDirectory(at: mountH, withIntermediateDirectories: true)
            var staleDrive = CloudDrive(name: "E2E Stale", remoteName: "e2esrc10", provider: .s3, mountPath: mountH.path)
            staleDrive.mountAtLogin = false
            staleDrive.vfs.cacheMode = .writes
            store.upsert(staleDrive)
            await mounts.mount(staleDrive)
            let staleDeadline = Date().addingTimeInterval(35)
            while Date() < staleDeadline && mounts.phase(for: staleDrive.id) != .mounted {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            check(mounts.phase(for: staleDrive.id) == .mounted, "stale-test drive mounts (setup)")
            if let pid = mounts.runtime(for: staleDrive.id).pid {
                // Worst case: SIGKILL the server; the NFS entry usually
                // goes stale, but macOS sometimes self-cleans it (the
                // probe recorded both). Either way the drive removal must
                // end with a CLEAN table or a surfaced refusal.
                Shell.signal(pid: pid, SIGKILL)
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                let wentStale = await rclone.isMounted(path: mountH.path)
                check(true, "SIGKILL settled (stale: \(wentStale))")
                do {
                    try await mounts.deleteDrive(staleDrive)
                    let cleaned = !(await rclone.isMounted(path: mountH.path))
                    check(cleaned, "deleteDrive cleared the stale mount (ladder worked)")
                } catch {
                    // The refusal path is equally correct (when the entry
                    // went stale): the message must name it.
                    let message = error.localizedDescription
                    check(message.contains("stale") || message.contains("unmounted"),
                          "deleteDrive refused with the stale-mount message (got: \(message.prefix(80)))")
                    // Cleanup for the summary.
                    _ = try? await rclone.unmountVolume(at: mountH.path, force: true)
                    _ = try? await Shell.run("/sbin/umount", ["-f", RcloneService.normalizeMountPath(mountH.path)], timeout: 15)
                    store.remove(driveID: staleDrive.id)
                }
            } else {
                check(false, "stale-test setup: no pid to kill")
            }
            try? await rclone.configDelete(name: "e2esrc10")
        } catch {
            check(false, "D2 section failed: \(error.localizedDescription)")
        }

        // 16. Startup orphan-sweep regression (v0.8.0): a REAL rclone
        // orphaned by an earlier session (parent gone, reparented to
        // launchd, the drive's signature in argv, no live mount) must be
        // retired by sweepOrphanedHelpers(), while a live mount's server
        // is never touched. The unit suite drives this against fake
        // binaries and /bin/sleep stand-ins; this is the real-binary leg.
        do {
            let binary = e2eRcloneURL(dependencies)
            try await rclone.configCreate(
                name: "e2esweep", type: "alias", parameters: ["remote": sourceDir.path])

            // The stray: a configured-but-never-mounted drive plus a real
            // serve-nfs child detached through a shell that exits
            // immediately, so rclone reparents to launchd (ppid 1) -
            // exactly the shape v0.6.0-era sessions leaked.
            let sweepMount = workRoot.appendingPathComponent("mnt-sweep", isDirectory: true)
            var strayDrive = CloudDrive(
                name: "Sweep Stray", remoteName: "e2esweep", provider: .s3, mountPath: sweepMount.path)
            strayDrive.mountAtLogin = false
            store.upsert(strayDrive)
            let logsDir = appSupport.appendingPathComponent("logs", isDirectory: true)
            try? fm.createDirectory(at: logsDir, withIntermediateDirectories: true)
            let strayLog = logsDir.appendingPathComponent("\(strayDrive.id.uuidString).log")
            _ = try await Shell.run(
                "/bin/sh",
                ["-c", "( \"\(binary.path)\" --config \"\(rclone.configURL.path)\" serve nfs e2esweep: --addr 127.0.0.1:0 --log-file \"\(strayLog.path)\" > /dev/null 2>&1 < /dev/null & )"],
                timeout: 10
            )

            // The pgrep signature must discover it (config path + remote
            // token + per-drive log token), and it must be a genuine
            // ppid-1 orphan - otherwise this scenario is not exercising
            // the sweep's real-world inputs.
            var strayPid: Int32?
            let findDeadline = Date().addingTimeInterval(10)
            while Date() < findDeadline {
                strayPid = (await rclone.findRclonePids(drive: strayDrive)).first
                if strayPid != nil { break }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            check(strayPid != nil, "orphan rclone discovered by the drive signature")
            if let strayPid {
                check(await rclone.isOrphan(pid: strayPid), "spawned stray reparented to launchd (ppid 1)")

                // A second drive, mounted normally through the app: its
                // live server must survive the sweep untouched.
                let liveMount = workRoot.appendingPathComponent("mnt-live", isDirectory: true)
                try? fm.createDirectory(at: liveMount, withIntermediateDirectories: true)
                var liveDrive = CloudDrive(
                    name: "Sweep Live", remoteName: "e2esweep", provider: .s3, mountPath: liveMount.path)
                liveDrive.mountAtLogin = false
                store.upsert(liveDrive)
                await mounts.mount(liveDrive)
                let liveDeadline = Date().addingTimeInterval(35)
                while Date() < liveDeadline && mounts.phase(for: liveDrive.id) != .mounted {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
                check(mounts.phase(for: liveDrive.id) == .mounted, "live drive mounted for the sweep scenario")
                let livePid = mounts.runtime(for: liveDrive.id).pid

                await mounts.sweepOrphanedHelpers()

                // The reap ladder verifies then SIGTERMs with a 3 s
                // grace; a real rclone exits on TERM well inside 15 s.
                let reapDeadline = Date().addingTimeInterval(15)
                var reaped = false
                while Date() < reapDeadline {
                    if !Shell.processAlive(pid: strayPid) { reaped = true; break }
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
                check(reaped, "startup sweep retired the orphaned rclone (pid \(strayPid))")
                if let livePid {
                    check(Shell.processAlive(pid: livePid), "live mount's server survived the sweep")
                }
                check(mounts.phase(for: liveDrive.id) == .mounted, "live drive still mounted after the sweep")

                // Cleanup: return the store and processes to quiet so the
                // section never leaks (the defensive kill only fires if
                // the sweep itself failed, which the check above already
                // flagged).
                await mounts.unmount(liveDrive)
                let quietDeadline = Date().addingTimeInterval(45)
                while Date() < quietDeadline && mounts.phase(for: liveDrive.id) == .unmounting {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
                if Shell.processAlive(pid: strayPid) {
                    Shell.signal(pid: strayPid, SIGKILL)
                }
                store.remove(driveID: strayDrive.id)
                store.remove(driveID: liveDrive.id)
                try? await rclone.configDelete(name: "e2esweep")
            } else {
                check(false, "sweep section: stray never became discoverable")
            }
        } catch {
            check(false, "sweep section failed: \(error.localizedDescription)")
        }

        print(failures.isEmpty ? "E2E: ALL CHECKS PASSED" : "E2E: \(failures.count) CHECK(S) FAILED")
        return failures.isEmpty ? 0 : 1
    }
}

let e2eExitCode = await E2ERunner.run()
exit(e2eExitCode)
