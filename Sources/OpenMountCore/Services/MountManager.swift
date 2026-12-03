import Foundation
import AppKit
import Darwin

/// Collects rclone startup milestones off the main actor.
final class MountStartupLog: @unchecked Sendable {
    private let lock = NSLock()
    private var port: Int?
    private var progress = MountProgress.connecting
    private var error: String?

    func consume(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        if let rcPort = RcloneService.parseRCPort(line: line) {
            port = rcPort
        } else if RcloneService.parseNFSPort(line: line) != nil {
            progress = .waitingForVolume
        } else if progress == .connecting && line.contains("vfs cache: queuing for upload") {
            progress = .restoringUploads
        }
        if let fatal = line.range(of: "CRITICAL:") {
            error = String(line[fatal.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
    }

    var snapshot: (port: Int?, progress: MountProgress, error: String?) {
        lock.lock()
        defer { lock.unlock() }
        return (port, progress, error)
    }
}

/// The mount orchestrator: turns drive configs into live mounts, owns the
/// rclone processes, tracks per-drive runtime state, reconciles orphans at
/// launch, and reacts to sleep/wake and network changes.
///
/// Lifecycle contract (all verified against rclone behavior):
/// - Mounts are foreground child processes; OpenMount owns their lifetime.
/// - Unmount ALWAYS runs `diskutil unmount` first; rclone exits by itself
///   once the volume is unmounted. Killing rclone first would leave a stale
///   NFS mount.
/// - rclone processes survive app termination: mounts log to per-drive
///   files (not pipes), stdio is /dev/null, and the next launch adopts
///   them (reconcileAtLaunch).
@MainActor
final class MountManager: ObservableObject {
    @Published private(set) var runtimes: [UUID: DriveRuntime] = [:]
    @Published private(set) var networkOnline = true

    private let store: ConfigStore
    private let rclone: RcloneService
    private let dependencies: DependencyManager

    private var processes: [UUID: LiveProcess] = [:]
    private var logTails: [UUID: LogFileTail] = [:]
    private var rcCredentials: [UUID: RCCredentials] = [:]
    private var logBuffers: [UUID: RingBuffer] = [:]
    private var expectedExit: Set<UUID> = []
    private var exitWatchers: [UUID: Task<Void, Never>] = [:]
    struct MountSession: Codable, Equatable {
        let pid: Int32
        let port: Int
        let credentials: RCCredentials
    }

    private var ejectTasks: [UUID: (token: UUID, task: Task<Bool, Never>)] = [:]
    private var statsPollers: [UUID: Task<Void, Never>] = [:]
    private var healthCheckInFlight = false

    /// Per-drive rclone log files (mode 600, truncated per mount session).
    /// Derived from the store's directory so test harnesses stay isolated
    /// from the real user App Support folder.
    private let logsDirectory: URL

    init(store: ConfigStore, rclone: RcloneService, dependencies: DependencyManager) {
        self.store = store
        self.rclone = rclone
        self.dependencies = dependencies
        let logs = store.directory.appendingPathComponent("logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: logs.path)
        self.logsDirectory = logs
    }

    func runtime(for id: UUID) -> DriveRuntime {
        runtimes[id] ?? DriveRuntime()
    }

    func phase(for id: UUID) -> MountPhase {
        runtime(for: id).phase
    }

    // MARK: - Mount

    func mount(_ drive: CloudDrive) async {
        let id = drive.id
        let current = phase(for: id)
        guard !current.isBusy, current != .mounted else { return }

        guard rclone.binaryURL != nil else {
            setFailed(id, "rclone is not installed. Use Get Started or Settings to install it first.")
            return
        }

        updateRuntime(id) { $0 = DriveRuntime(phase: .mounting) }
        logBuffers[id] = RingBuffer()

        // Only the process spawned by THIS call may be rolled back (or its
        // half-mount force-unmounted) in the catch below. A foreign volume
        // occupying the mount path throws before any spawn; the catch must
        // never touch it.
        var spawned: LiveProcess?
        let startupLog = MountStartupLog()

        do {
            // Stale mount check FIRST: listing a stale NFS mount point can
            // block, so never touch the path before we know the target is
            // clean (reviewer hardening).
            if await rclone.isMounted(path: drive.mountPath) {
                throw RcloneError.unexpectedMountState(
                    "Something is already mounted at \(drive.mountPath). If this is a leftover OpenMount mount, relaunch the app to adopt it, or eject it in Finder."
                )
            }

            // Defensive: a process we still own from a previous attempt
            // must not be alive when starting a new mount. If it somehow
            // is, clean it up WITHOUT unmounting anything (the mount table
            // is clean at this point).
            if let owned = processes[id], owned.isRunning {
                owned.terminate()
                _ = await owned.exitStatus(timeout: 5)
                processes[id] = nil
            }

            try await ensureMountPoint(at: drive.mountPath)

            let backend = drive.backend.resolved
            let rc = RCCredentials.random()
            let buffer = logBuffers[id] ?? RingBuffer()
            let logFile = logsDirectory.appendingPathComponent("\(drive.id.uuidString).log")

            let spawn = try rclone.startMount(drive: drive, backend: backend, rc: rc, logFile: logFile) { line in
                if !line.contains("as authenticated user") { buffer.append(line) }
                startupLog.consume(line)
            }
            spawned = spawn.process
            processes[id] = spawn.process
            logTails[id] = spawn.logTail
            rcCredentials[id] = rc
            updateRuntime(id) {
                $0.pid = spawn.process.pid
                $0.backend = backend
                $0.isExternal = false
            }

            // rclone restores pending VFS writes before exposing the NFS
            // mount. Large queues can take more than 30 seconds to load.
            try await rclone.waitForMount(path: drive.mountPath, process: spawn.process, timeout: 180) {
                let progress = startupLog.snapshot.progress
                if self.runtime(for: id).mountProgress != progress {
                    self.updateRuntime(id) { $0.mountProgress = progress }
                }
            }
            var port = startupLog.snapshot.port
            if port == nil {
                try? await Task.sleep(nanoseconds: 50_000_000)
                port = startupLog.snapshot.port
            }
            if port == nil, let text = try? String(contentsOf: logFile, encoding: .utf8) {
                for line in text.split(separator: "\n") {
                    if let parsed = RcloneService.parseRCPort(line: String(line)) {
                        port = parsed
                    }
                }
            }
            if let port {
                saveSession(MountSession(pid: spawn.process.pid, port: port, credentials: rc), for: id)
            }

            updateRuntime(id) {
                $0.phase = .mounted
                $0.startedAt = Date()
                $0.rcPort = port
            }
            Log.mount.info("Mounted \(drive.name, privacy: .public) at \(drive.mountPath, privacy: .public) via \(backend.rawValue)")

            installExitWatcher(for: drive)
            installStatsPoller(for: drive)
        } catch {
            // Roll back only what THIS call started. A foreign volume at
            // the mount path (USB disk, DMG, share) must never be unmounted
            // by us; it is indistinguishable from "not ours" only until we
            // spawned, so the force-unmount is gated on our own spawn.
            if let process = spawned {
                if process.isRunning {
                    process.terminate()
                    _ = await process.exitStatus(timeout: 5)
                }
                // The mount may have appeared between the timeout and the
                // kill; a terminated rclone with a live NFS mount leaves a
                // stale entry.
                if await rclone.isMounted(path: drive.mountPath) {
                    _ = try? await rclone.unmountVolume(at: drive.mountPath, force: true)
                }
                if processes[id] === process {
                    processes[id] = nil
                }
            } else {
                processes[id] = nil
            }
            stopWatchers(id)
            rcCredentials[id] = nil
            setFailed(id, startupLog.snapshot.error ?? error.localizedDescription)
        }
    }

    // MARK: - Unmount

    func unmount(_ drive: CloudDrive, force: Bool = false) async {
        let id = drive.id
        guard phase(for: id) == .mounted, !runtime(for: id).batchUploadInProgress else { return }

        updateRuntime(id) { $0.phase = .unmounting }
        expectedExit.insert(id)
        defer { expectedExit.remove(id) }

        do {
            // 1. Unmount the volume (safe order: volume first, rclone exits
            //    by itself). Graceful first; force only when asked.
            _ = try await rclone.unmountVolume(at: drive.mountPath, force: force)
            if await rclone.isMounted(path: drive.mountPath) {
                if force {
                    throw RcloneError.unexpectedMountState("Force unmount did not remove \(drive.mountPath).")
                }
                throw RcloneError.unexpectedMountState(
                    "\(drive.name) is busy (files open, or uploads in flight). Close the files and try again, or use Force Unmount."
                )
            }

            // 2. Wait for rclone to exit by itself; escalate only if needed.
            if let process = processes[id] {
                _ = await process.exitStatus(timeout: 10)
                if process.isRunning {
                    Log.mount.info("rclone did not exit after unmount; terminating")
                    process.terminate()
                    _ = await process.exitStatus(timeout: 5)
                }
                if process.isRunning {
                    process.forceKill()
                    _ = await process.exitStatus(timeout: 3)
                }
            } else if let pid = runtime(for: id).pid {
                await waitForExternalExit(drive: drive, pid: pid)
            }

            cleanupAfterUnmount(drive)
            updateRuntime(id) {
                $0.phase = .unmounted
                $0.mountProgress = .connecting
                $0.uploadStatus = nil
                $0.pid = nil
                $0.rcPort = nil
                $0.startedAt = nil
                $0.isExternal = false
                $0.cacheBytes = nil
                $0.lastError = nil
                $0.logTail = []
            }
            removeMountPointIfCustom(drive)
        } catch {
            // F1 invariant: if the volume is still mounted, the drive STAYS
            // mounted (rclone stays alive, watchers stay installed) and the
            // failure is surfaced as a warning, never as a phase flip that
            // would let the next toggle kill a live mount.
            let stillMounted = await rclone.isMounted(path: drive.mountPath)
            if stillMounted {
                // A dead server behind a live mount table entry is stale,
                // not busy: force-clean it instead of showing a phantom
                // "Mounted" with a dead pid.
                let ownedAlive = processes[id]?.isRunning
                    ?? runtime(for: id).pid.map { Shell.processAlive(pid: $0) }
                    ?? true
                if ownedAlive {
                    updateRuntime(id) {
                        $0.phase = .mounted
                        $0.lastError = error.localizedDescription
                    }
                } else {
                    _ = try? await rclone.unmountVolume(at: drive.mountPath, force: true)
                    cleanupAfterUnmount(drive)
                    setFailed(id, "The mount was lost while unmounting (\(error.localizedDescription))")
                }
            } else {
                // The volume is gone: fully torn down but marked failed.
                cleanupAfterUnmount(drive)
                setFailed(id, error.localizedDescription)
            }
        }
    }

    private func cleanupAfterUnmount(_ drive: CloudDrive) {
        stopWatchers(drive.id)
        processes[drive.id] = nil
        rcCredentials[drive.id] = nil
    }

    func toggle(_ drive: CloudDrive) {
        if phase(for: drive.id) == .mounted {
            requestEject(drive)
        } else {
            Task { await mount(drive) }
        }
    }

    @discardableResult
    func requestEject(_ drive: CloudDrive) -> Task<Bool, Never>? {
        let id = drive.id
        guard phase(for: id) == .mounted else { return nil }
        if let existing = ejectTasks[id], !existing.task.isCancelled { return existing.task }
        let token = UUID()
        updateRuntime(id) { $0.waitingToEject = true; $0.lastError = nil }
        let task = Task { [weak self] in
            guard let self else { return false }
            defer {
                if self.ejectTasks[id]?.token == token {
                    self.ejectTasks[id] = nil
                    if self.runtimes[id] != nil { self.updateRuntime(id) { $0.waitingToEject = false } }
                }
            }
            return await self.ejectWhenDrained(drive)
        }
        ejectTasks[id] = (token, task)
        return task
    }

    func cancelEject(_ drive: CloudDrive) {
        let id = drive.id
        ejectTasks[id]?.task.cancel()
        ejectTasks[id] = nil
        if runtimes[id] != nil {
            updateRuntime(id) { $0.waitingToEject = false }
        }
    }

    private func ejectWhenDrained(_ drive: CloudDrive) async -> Bool {
        let id = drive.id
        let pid = runtime(for: id).pid
        var firstEmptyCheck: Date?
        while !Task.isCancelled && phase(for: id) == .mounted && runtime(for: id).pid == pid {
            if runtime(for: id).batchUploadInProgress {
                firstEmptyCheck = nil
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                continue
            }
            let status = await activeClient(for: id)?.stats()?.diskCache?.uploadStatus
            guard !Task.isCancelled, phase(for: id) == .mounted, runtime(for: id).pid == pid else { return false }
            updateRuntime(id) { $0.uploadStatus = status }
            if let status {
                if status.isDrained {
                    if let firstEmptyCheck, Date().timeIntervalSince(firstEmptyCheck) >= 1 {
                        do {
                            if try await !hasPendingCacheWrites(drive), !Task.isCancelled,
                               phase(for: id) == .mounted, runtime(for: id).pid == pid {
                                await unmount(drive)
                                return phase(for: id) == .unmounted
                            }
                        } catch {
                            updateRuntime(id) { $0.lastError = "Could not verify the write-back cache: \(error.localizedDescription)" }
                            return false
                        }
                    }
                    firstEmptyCheck = firstEmptyCheck ?? Date()
                } else {
                    firstEmptyCheck = nil
                }
                updateRuntime(id) {
                    $0.lastError = status.errors > 0 || status.outOfSpace
                        ? "Some writes need attention. Check Upload Queue before ejecting." : nil
                }
            } else {
                firstEmptyCheck = nil
                // Older OpenMount versions did not save RC credentials. A
                // fresh disk scan plus a normal OS unmount supports their
                // adopted volumes without treating an unavailable API as zero.
                if activeClient(for: id) == nil || drive.readOnly {
                    do {
                        if try await !hasPendingCacheWrites(drive), !Task.isCancelled,
                           phase(for: id) == .mounted, runtime(for: id).pid == pid {
                            await unmount(drive)
                            return phase(for: id) == .unmounted
                        }
                    } catch {
                        updateRuntime(id) { $0.lastError = error.localizedDescription }
                    }
                }
                updateRuntime(id) { $0.lastError = "Waiting to verify pending writes before ejecting." }
            }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }
        return false
    }

    @discardableResult
    func ejectAll() async -> Bool {
        let tasks = store.drives.compactMap { requestEject($0) }
        var succeeded = true
        for task in tasks {
            if await !task.value { succeeded = false }
        }
        return succeeded
    }

    @discardableResult
    func applyMountOptions(_ draft: CloudDrive) async throws -> Bool {
        let id = draft.id
        guard let current = store.drive(id: id), !phase(for: id).isBusy else {
            throw RcloneError.unexpectedMountState("The drive changed state. Reopen its options and try again.")
        }
        let mountFlagsChanged = draft.backend != current.backend
            || draft.vfs != current.vfs
            || draft.readOnly != current.readOnly
        let remount = phase(for: id) == .mounted && mountFlagsChanged
        if remount {
            guard let eject = requestEject(current), await eject.value else { return false }
        }
        do {
            if (draft.readOnly != current.readOnly || draft.vfs.cacheMode != current.vfs.cacheMode),
               try await hasPendingCacheWrites(current) {
                throw RcloneError.unexpectedMountState("Reconnect with the existing options and let pending writes finish before changing write or cache mode.")
            }
            if remount {
                guard !phase(for: id).isMountedLike, !phase(for: id).isBusy else {
                    throw RcloneError.unexpectedMountState("The drive changed state. Reopen its options and try again.")
                }
            } else {
                guard !phase(for: id).isBusy else {
                    throw RcloneError.unexpectedMountState("The drive changed state. Reopen its options and try again.")
                }
            }
            let updated = try store.updateDrive(id) {
                $0.backend = draft.backend
                $0.vfs = draft.vfs
                $0.readOnly = draft.readOnly
                $0.mountAtLogin = draft.mountAtLogin
            }
            if remount {
                await mount(updated)
                if case .failed(let message) = phase(for: id) {
                    throw RcloneError.unexpectedMountState("Options were saved. Remount failed: \(message)")
                }
            }
            return true
        } catch {
            if remount, phase(for: id) == .unmounted { await mount(current) }
            throw error
        }
    }

    func hasPendingCacheWrites(_ drive: CloudDrive) async throws -> Bool {
        let path = store.driveCacheDirectory(driveID: drive.id).appendingPathComponent("vfsMeta")
        return try await Task.detached(priority: .utility) {
            try Self.cacheContainsDirtyMetadata(at: path)
        }.value
    }

    nonisolated private static func cacheContainsDirtyMetadata(at path: URL) throws -> Bool {
        let fm = FileManager.default
        do {
            _ = try path.resourceValues(forKeys: [.isDirectoryKey])
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return false
        }
        var enumerationError: Error?
        guard let files = fm.enumerator(at: path, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles], errorHandler: { _, error in
            enumerationError = error
            return false
        }) else { throw RcloneError.unexpectedMountState("Could not read the write-back cache.") }
        struct Metadata: Decodable { let Dirty: Bool }
        for case let file as URL in files where try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
            if try JSONDecoder().decode(Metadata.self, from: Data(contentsOf: file)).Dirty { return true }
        }
        if let enumerationError { throw enumerationError }
        return false
    }

    // MARK: - Re-authorization

    /// Re-runs the browser sign-in for an OAuth drive's account and
    /// stores the fresh token in the (possibly shared) remote section -
    /// every drive on that account benefits - then remounts. For
    /// OneDrive the default drive is re-discovered and drive_id /
    /// drive_type refreshed alongside the token (rclone requires them).
    /// The OAuthService is passed in by the caller (the UI owns it).
    func reauthorize(_ drive: CloudDrive, oauth: OAuthService) async {
        guard drive.provider.authKind == .oauth else { return }
        guard !phase(for: drive.id).isBusy else { return }

        do {
            let token = try await oauth.authorize(provider: drive.provider, rclone: rclone)
            var parameters: [String: String] = ["token": token]
            if drive.provider == .oneDrive,
               let accessToken = AccountIdentityResolver.parseAccessToken(from: token),
               let oneDrive = await AccountIdentityResolver.oneDriveDefaultDrive(accessToken: accessToken) {
                parameters["drive_id"] = oneDrive.id
                parameters["drive_type"] = oneDrive.driveType
            }
            // The section may be missing entirely (config wiped, hand
            // edited, or a v0.1.0-era removal): recreate it - `config
            // update` alone errors on a missing section. Either way the
            // drive's saved remote name is the account's home again.
            if await rclone.remoteExists(name: drive.remoteName) {
                try await rclone.configUpdate(name: drive.remoteName, parameters: parameters)
            } else {
                try await rclone.configCreate(
                    name: drive.remoteName,
                    type: drive.provider.rcloneType,
                    parameters: parameters
                )
            }

            // Best-effort label refresh (never blocks the remount).
            // Every drive sharing this account remote gets the fresh
            // label, not just the one that triggered the repair.
            if let label = await AccountIdentityResolver.resolve(
                provider: drive.provider,
                remoteName: drive.remoteName,
                tokenJSON: token,
                rclone: rclone
            ) {
                for var sibling in store.drives where sibling.remoteName == drive.remoteName && sibling.accountLabel != label {
                    sibling.accountLabel = label
                    store.upsert(sibling)
                }
                // Remount with the updated drive model.
                var updated = drive
                updated.accountLabel = label
                await mount(updated)
                return
            }
            await mount(drive)
        } catch OAuthError.cancelled {
            // The user aborted the browser flow: the drive was never
            // broken by us, put it back exactly where it was.
        } catch {
            setFailed(drive.id, "Re-authorization failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Drive removal

    /// Unmounts (force fallback), deletes the rclone remote(s), removes the
    /// drive from the store.
    func deleteDrive(_ drive: CloudDrive, force: Bool = false) async throws {
        let current = phase(for: drive.id)
        guard !current.isBusy, !runtime(for: drive.id).batchUploadInProgress else {
            throw RcloneError.unexpectedMountState(
                "\(drive.name) is busy \(current == .mounting ? "mounting" : "unmounting"). Wait a moment and try again."
            )
        }
        guard try await !hasPendingCacheWrites(drive) else {
            throw RcloneError.unexpectedMountState("This drive still has pending writes. Mount it and let the uploads finish before removing it.")
        }
        if current.isMountedLike {
            await unmount(drive, force: force)
        }
        // Only force-clean a path that is actually ours: a foreign volume
        // occupying the drive's path must survive drive deletion untouched.
        if await rclone.isMounted(path: drive.mountPath) {
            var ownsLiveMount = current.isMountedLike
            if !ownsLiveMount {
                let pids = await rclone.findRclonePids(drive: drive)
                ownsLiveMount = !pids.isEmpty
            }
            if ownsLiveMount {
                _ = try? await rclone.unmountVolume(at: drive.mountPath, force: true)
            }
        }
        guard try await !hasPendingCacheWrites(drive) else {
            throw RcloneError.unexpectedMountState("This drive still has pending writes. Mount it and let the uploads finish before removing it.")
        }
        // The base remote is one account's sign-in and may be shared by
        // several drives (multi-account setups mount one account more
        // than once): delete it only when this was its last drive. The
        // crypt overlay is per-drive and always dies with the drive.
        if store.drivesSharingRemote(drive.remoteName, excluding: drive.id).isEmpty {
            try await rclone.configDelete(name: drive.remoteName)
        }
        if let cryptRemote = drive.cryptRemoteName {
            try? await rclone.configDelete(name: cryptRemote)
        }
        // The drive's private VFS cache directory dies with the drive.
        let cacheDir = ConfigStore.driveCacheDirectory(root: rclone.configURL.deletingLastPathComponent(), driveID: drive.id)
        if FileManager.default.fileExists(atPath: cacheDir.path) {
            try? FileManager.default.removeItem(atPath: cacheDir.path)
        }
        stopWatchers(drive.id)
        processes[drive.id] = nil
        runtimes[drive.id] = nil
        store.remove(driveID: drive.id)
    }

    // MARK: - Finder

    func openInFinder(_ drive: CloudDrive) {
        let url = URL(fileURLWithPath: drive.mountPath)
        NSWorkspace.shared.open(url)
    }

    func activeClient(for id: UUID) -> RcloneRCClient? {
        let runtime = runtime(for: id)
        guard runtime.phase == .mounted, let credentials = rcCredentials[id] else { return nil }
        return RcloneRCClient(port: runtime.rcPort, credentials: credentials)
    }

    func uploadMissing(_ files: [BatchFile], from local: URL, to remote: String, on drive: CloudDrive) async throws {
        let id = drive.id
        guard let current = store.drive(id: id), !current.readOnly,
              current.mountedRemote == drive.mountedRemote,
              !runtime(for: id).waitingToEject, !runtime(for: id).batchUploadInProgress,
              let client = activeClient(for: id) else {
            throw RcloneError.unexpectedMountState("Reconnect with write access before uploading missing files.")
        }
        updateRuntime(id) { $0.batchUploadInProgress = true }
        defer { updateRuntime(id) { $0.batchUploadInProgress = false } }
        guard let status = await client.stats()?.diskCache?.uploadStatus, status.isDrained,
              try await !hasPendingCacheWrites(current), phase(for: id) == .mounted else {
            throw RcloneError.unexpectedMountState("Wait for the mount's upload queue to finish before uploading missing files.")
        }
        try await rclone.uploadMissing(files, from: local, to: remote)
    }

    func uploadQueue(for drive: CloudDrive) async throws -> [VFSQueueEntry] {
        guard let client = activeClient(for: drive.id) else {
            throw RcloneError.unexpectedMountState("Upload queue is unavailable for this mount. Reconnect from OpenMount to enable it.")
        }
        return try await client.uploadQueue()
    }

    func uploadError(for path: String, drive: CloudDrive) -> String? {
        let marker = ": \(path): vfs cache: "
        let lines = logLines(for: drive.id)
        for line in lines.reversed() where line.contains("ERROR") {
            if let range = line.range(of: marker) {
                return String(line[range.upperBound...])
            }
        }
        return nil
    }

    func logLines(for id: UUID) -> [String] {
        let live = logBuffers[id]?.snapshot ?? []
        return live.isEmpty ? runtime(for: id).logTail : live
    }

    func clearWarning(for id: UUID) {
        guard phase(for: id) == .mounted else { return }
        updateRuntime(id) { $0.lastError = nil }
    }

    func canRefreshFolders(_ drive: CloudDrive) -> Bool {
        activeClient(for: drive.id) != nil
    }

    func refreshFinderSelection(_ items: [URL]) async throws {
        let mountedDrives = store.drives.filter { phase(for: $0.id) == .mounted }
        let targets = try await Task.detached(priority: .userInitiated) {
            let roots = mountedDrives.map { (drive: $0, path: Self.mountPathComponents($0.mountPath)) }
                .sorted { $0.path.count > $1.path.count }
            var seen = Set<[String]>()
            return try items.compactMap { item -> (folder: URL, drive: CloudDrive)? in
                guard item.isFileURL else {
                    throw RcloneError.unexpectedMountState("Select a file or folder in Finder.")
                }
                let values = try item.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
                let isFolder = values.isDirectory == true && values.isPackage != true
                let folder = isFolder ? item : item.deletingLastPathComponent()
                let path = Self.mountPathComponents(folder.path)
                guard let owner = roots.first(where: { path.starts(with: $0.path) }) else {
                    throw RcloneError.unexpectedMountState("Select a file or folder on a drive mounted by OpenMount.")
                }
                guard seen.insert(path).inserted else { return nil }
                return (folder, owner.drive)
            }
        }.value

        for target in targets {
            try await refreshFolder(target.folder, on: target.drive)
        }
    }

    func refreshFolder(_ folder: URL, on drive: CloudDrive) async throws {
        guard let client = activeClient(for: drive.id) else {
            throw RcloneError.unexpectedMountState("Eject and remount this drive in OpenMount to refresh folders.")
        }
        guard let path = Self.relativeFolderPath(folder, mountPath: drive.mountPath) else {
            throw RcloneError.unexpectedMountState("Choose a folder inside \(drive.name).")
        }
        // NFS directory entries are separately cached by macOS. Refresh the
        // parent's metadata first so the child's updated attributes are visible
        // when the kernel revalidates its directory listing.
        if runtime(for: drive.id).backend == .nfs && !path.isEmpty {
            let parent = path.split(separator: "/").dropLast().joined(separator: "/")
            try await client.refreshDirectory(parent)
        }
        try await client.refreshDirectory(path)
    }

    nonisolated static func relativeFolderPath(_ folder: URL, mountPath: String) -> String? {
        let root = mountPathComponents(mountPath)
        let target = mountPathComponents(folder.path)
        guard target.starts(with: root) else { return nil }
        return target.dropFirst(root.count).joined(separator: "/")
    }

    nonisolated private static func mountPathComponents(_ path: String) -> [String] {
        URL(fileURLWithPath: RcloneService.normalizeMountPath(path)).standardizedFileURL.pathComponents
    }

    private func sessionURL(for id: UUID) -> URL {
        logsDirectory.appendingPathComponent("\(id.uuidString).session.json")
    }

    private func saveSession(_ session: MountSession, for id: UUID) {
        let url = sessionURL(for: id)
        do {
            try JSONEncoder().encode(session).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Launch reconciliation

    /// Adopts mounts that survived the app: entries in the mount table get
    /// marked mounted ONLY when their rclone process is still around
    /// (matched via pgrep on our config path + the drive's argv signature).
    /// A foreign volume occupying a drive's path is reported, never
    /// adopted - ejecting it later must stay the user's decision.
    func reconcileAtLaunch() async {
        let table = await rclone.mountTable()
        for drive in store.drives {
            let normalized = RcloneService.normalizeMountPath(drive.mountPath)
            guard table.contains(where: { $0.mountPoint == drive.mountPath || $0.mountPoint == normalized }) else {
                // Remove stale session/log artifacts left by a mount that ended while the app was closed.
                try? FileManager.default.removeItem(at: sessionURL(for: drive.id))
                try? FileManager.default.removeItem(at: logsDirectory.appendingPathComponent("\(drive.id.uuidString).log"))
                continue
            }
            let pids = await rclone.findRclonePids(drive: drive)
            let data = try? Data(contentsOf: sessionURL(for: drive.id))
            let session = data.flatMap { try? JSONDecoder().decode(MountSession.self, from: $0) }
            if let adopted = Self.selectAdoptedSession(pids: pids, session: session) {
                rcCredentials[drive.id] = adopted.session?.credentials
                attachAdoptedLogTail(for: drive.id)
                updateRuntime(drive.id) {
                    $0.phase = .mounted
                    $0.pid = adopted.pid
                    $0.isExternal = true
                    $0.startedAt = Date()
                    $0.rcPort = adopted.session?.port
                    $0.backend = drive.backend.resolved
                }
                installStatsPoller(for: drive)
                Log.mount.info("Adopted existing mount for \(drive.name, privacy: .public) (pid \(adopted.pid))")
            } else {
                setFailed(
                    drive.id,
                    "\(drive.mountPath) is occupied by a volume that is not an OpenMount mount. Eject it in Finder (or remove the directory) and mount \(drive.name) again."
                )
            }
        }
    }

    nonisolated static func selectAdoptedSession(
        pids: [Int32],
        session: MountSession?
    ) -> (pid: Int32, session: MountSession?)? {
        guard !pids.isEmpty else { return nil }
        if let session,
           (1...65535).contains(session.port),
           pids.contains(session.pid) {
            return (session.pid, session)
        }
        return (pids.last!, nil)
    }

    private func attachAdoptedLogTail(for id: UUID) {
        let logFile = logsDirectory.appendingPathComponent("\(id.uuidString).log")
        guard FileManager.default.fileExists(atPath: logFile.path) else { return }
        let buffer = RingBuffer()
        if let handle = try? FileHandle(forReadingFrom: logFile) {
            let size = (try? handle.seekToEnd()) ?? 0
            let offset = size > 65_536 ? size - 65_536 : 0
            try? handle.seek(toOffset: offset)
            let data = (try? handle.readToEnd()) ?? Data()
            try? handle.close()
            let text = String(decoding: data, as: UTF8.self)
            var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            if offset > 0, !lines.isEmpty { lines.removeFirst() }
            for line in lines where !line.isEmpty && !line.contains("as authenticated user") {
                buffer.append(line)
            }
        }
        logBuffers[id] = buffer
        logTails[id]?.stop()
        logTails[id] = try? LogFileTail(url: logFile, startAtEnd: true) { line in
            if !line.contains("as authenticated user") { buffer.append(line) }
        }
    }

    func mountDrivesFlaggedForLogin() async {
        for drive in store.drives where drive.mountAtLogin && phase(for: drive.id) == .unmounted {
            await mount(drive)
        }
    }

    // MARK: - Sleep / wake / network

    func handleWake() async {
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        await healthCheck()
    }

    func handleNetworkChange(online: Bool) {
        networkOnline = online
        guard online, store.settings.remountOnWake else { return }
        Task { await healthCheck() }
    }

    /// Verifies every "mounted" drive is actually alive; remounts login
    /// drives that died during sleep/offline; refreshes caches of survivors.
    /// Single-flight: wake and network events can fire in quick succession,
    /// and overlapping passes could double-mount (reviewer hardening).
    private func healthCheck() async {
        guard !healthCheckInFlight else { return }
        healthCheckInFlight = true
        defer { healthCheckInFlight = false }

        for drive in store.drives {
            let id = drive.id
            guard phase(for: id) == .mounted else { continue }
            let mounted = await rclone.isMounted(path: drive.mountPath)
            if !mounted {
                stopWatchers(id)
                if let process = processes[id] {
                    process.terminate()
                    _ = await process.exitStatus(timeout: 5)
                    processes[id] = nil
                }
                // The terminate may itself have left a stale entry.
                if await rclone.isMounted(path: drive.mountPath) {
                    _ = try? await rclone.unmountVolume(at: drive.mountPath, force: true)
                }
                rcCredentials[id] = nil
                if drive.mountAtLogin && store.settings.remountOnWake {
                    updateRuntime(id) { $0.phase = .unmounted; $0.pid = nil; $0.rcPort = nil }
                    await mount(drive)
                } else {
                    setFailed(id, "The mount was lost during sleep or a network change.")
                }
            } else if let port = runtime(for: id).rcPort, let creds = rcCredentials[id],
                      let client = RcloneRCClient(port: port, credentials: creds) {
                Task { await client.refresh() }
            }
        }
    }

    // MARK: - Mount points

    /// Mount points must exist and be empty. /Volumes is root-owned, so the
    /// first mount of each drive shows ONE administrator password dialog
    /// (mkdir + chown). The directory is kept after unmount so the prompt
    /// never repeats.
    private func ensureMountPoint(at path: String) async throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: path) {
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw RcloneError.unexpectedMountState("\(path) exists but is not a directory.")
            }
            let contents = (try? fm.contentsOfDirectory(atPath: path)) ?? []
            if !contents.isEmpty {
                throw RcloneError.unexpectedMountState("\(path) already exists and is not empty.")
            }
            return
        }
        do {
            try fm.createDirectory(atPath: path, withIntermediateDirectories: false)
            return
        } catch {
            // Fall through to the privileged path (typical for /Volumes).
        }
        let command = "mkdir -p \(PrivilegedRunner.shEscaped(path)) && chown \(PrivilegedRunner.shEscaped(NSUserName())) \(PrivilegedRunner.shEscaped(path))"
        try await PrivilegedRunner.run(command)
        guard fm.fileExists(atPath: path) else {
            throw RcloneError.unexpectedMountState("The mount point at \(path) could not be created.")
        }
    }

    /// Remove mount point directories outside /Volumes after unmount (they
    /// are user-created, so no admin prompt is needed to recreate them).
    /// POSIX `rmdir` removes the directory only when empty.
    private func removeMountPointIfCustom(_ drive: CloudDrive) {
        guard !drive.mountPath.hasPrefix("/Volumes/") else { return }
        _ = Darwin.rmdir(drive.mountPath)
    }

    // MARK: - Watchers and pollers

    /// Watches for unexpected process death while mounted (crash, OOM kill).
    private func installExitWatcher(for drive: CloudDrive) {
        let id = drive.id
        guard let process = processes[id], exitWatchers[id] == nil else { return }
        exitWatchers[id] = Task { [weak self] in
            let code = await process.exitStatus()
            guard let self, !Task.isCancelled else { return }
            guard !self.expectedExit.contains(id) else { return }
            self.processes[id] = nil
            self.rcCredentials[id] = nil
            self.stopWatchers(id)
            // A dead NFS server leaves a stale mount entry; clean it up.
            if await self.rclone.isMounted(path: drive.mountPath) {
                _ = try? await self.rclone.unmountVolume(at: drive.mountPath, force: true)
            }
            self.setFailed(id, "rclone exited unexpectedly (code \(code)). \(drive.name) was unmounted.")
        }
    }

    /// Polls the live mount for write-back progress and disk cache use.
    private func installStatsPoller(for drive: CloudDrive) {
        let id = drive.id
        guard let client = activeClient(for: id) else { return }
        statsPollers[id] = Task { [weak self] in
            while !Task.isCancelled {
                let stats = await client.stats()
                guard let self, !Task.isCancelled, self.phase(for: id) == .mounted else { return }
                if stats == nil,
                   self.runtime(for: id).isExternal,
                   !self.expectedExit.contains(id),
                   let pid = self.runtime(for: id).pid,
                   !Shell.processAlive(pid: pid) {
                    self.rcCredentials[id] = nil
                    self.stopWatchers(id)
                    if await self.rclone.isMounted(path: drive.mountPath) {
                        _ = try? await self.rclone.unmountVolume(at: drive.mountPath, force: true)
                    }
                    self.setFailed(id, "rclone exited unexpectedly. \(drive.name) was unmounted.")
                    return
                }
                self.updateRuntime(id) {
                    $0.cacheBytes = stats?.diskCache?.bytesUsed
                    $0.uploadStatus = stats?.diskCache?.uploadStatus
                }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    private func stopWatchers(_ id: UUID) {
        try? FileManager.default.removeItem(at: sessionURL(for: id))
        exitWatchers[id]?.cancel()
        exitWatchers[id] = nil
        statsPollers[id]?.cancel()
        statsPollers[id] = nil
        logTails[id]?.stop()
        logTails[id] = nil
        // Every teardown path (unmount, mount failure, unexpected exit,
        // health-check loss, drive deletion) goes through here: remove the
        // drive's log file so nothing accumulates.
        let logFile = logsDirectory.appendingPathComponent("\(id.uuidString).log")
        if FileManager.default.fileExists(atPath: logFile.path) {
            try? FileManager.default.removeItem(at: logFile)
        }
    }

    /// Waits for an adopted (not owned) pid to exit after unmount, then
    /// escalates to SIGTERM/SIGKILL. Re-verifies ownership before every
    /// signal: pids get recycled, and a wrong guess would kill another
    /// drive's live rclone (reviewer hardening).
    private func waitForExternalExit(drive: CloudDrive, pid: Int32) async {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if !Shell.processAlive(pid: pid) { return }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        var owners = await rclone.findRclonePids(drive: drive)
        if owners.contains(pid) {
            Shell.signal(pid: pid, SIGTERM)
            let killDeadline = Date().addingTimeInterval(3)
            while Date() < killDeadline {
                if !Shell.processAlive(pid: pid) { return }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            owners = await rclone.findRclonePids(drive: drive)
            if owners.contains(pid) {
                Shell.signal(pid: pid, SIGKILL)
            }
        }
    }

    // MARK: - Runtime state plumbing

    private func updateRuntime(_ id: UUID, _ mutate: (inout DriveRuntime) -> Void) {
        var runtime = runtimes[id] ?? DriveRuntime()
        mutate(&runtime)
        runtimes[id] = runtime
    }

    private func setFailed(_ id: UUID, _ message: String) {
        let logTail = logBuffers[id]?.snapshot ?? []
        updateRuntime(id) {
            $0.phase = .failed(message)
            $0.logTail = logTail.isEmpty ? $0.logTail : logTail
        }
        Log.mount.error("Drive \(id.uuidString, privacy: .public) failed: \(message, privacy: .public)")
    }
}
