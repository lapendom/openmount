// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Foundation
import AppKit

/// Collects parsed ports from the live rclone log stream (called on a
/// background reader queue, hence the lock).
final class PortHolder: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var rcPort: Int?
    private(set) var nfsPort: Int?

    func consume(line: String) {
        if let port = RcloneService.parseRCPort(line: line) {
            lock.lock()
            rcPort = port
            lock.unlock()
        }
        if let port = RcloneService.parseNFSPort(line: line) {
            lock.lock()
            nfsPort = port
            lock.unlock()
        }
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
    private var statsPollers: [UUID: Task<Void, Never>] = [:]
    private var mountingTimers: [UUID: Task<Void, Never>] = [:]
    /// Drives whose user asked the upload drain to stop waiting. Consumed
    /// by the drain loop, cleared when that drain ends.
    private(set) var uploadDrainSkips: Set<UUID> = []
    private var healthCheckInFlight = false
    /// The mount wait ceiling, overridable for tests. Production uses
    /// Brand.defaultMountWaitSeconds (180 s); tests that exercise the
    /// timeout-rollback path pass 2 s so the suite does not burn the
    /// full 3 minutes waiting for a deliberate hang.
    var mountWaitTimeout: TimeInterval = TimeInterval(Brand.defaultMountWaitSeconds)
    /// Whether privileged administrator prompts are allowed for /Volumes
    /// mount points and the /etc/hosts alias. Overridable in tests.
    var promptsForAdministrator: Bool = Brand.promptsForAdministrator
    /// Tick interval for updating mountingElapsedSeconds while mounting.
    var mountingTickIntervalNanoseconds: UInt64 = 1_000_000_000
    /// Poll interval between vfs/stats checks during unmount upload drain.
    var drainPollIntervalNanoseconds: UInt64 = 1_000_000_000
    /// Stats-poller wake interval. Injectable so tests can prove the
    /// poller's lifecycle (busy-unmount restore) without waiting 20 s.
    var statsPollIntervalNanoseconds: UInt64 = 20_000_000_000
    /// The server name for NFS mount specs: "OpenMount" when the hosts
    /// alias is (or becomes) available, "localhost" otherwise. Resolved
    /// once per app session - the alias ensure shows at most one admin
    /// prompt. Injected in tests.
    var serverNameProvider: (() -> String)?
    private var cachedServerName: String?

    private func resolvedServerName() async -> String {
        if let cachedServerName { return cachedServerName }
        let name: String
        if let serverNameProvider {
            name = serverNameProvider()
        } else {
            name = await ServerHostsAlias.ensure(
                osascriptPath: rclone.binaries.osascript,
                promptsAllowed: promptsForAdministrator
            )
        }
        cachedServerName = name
        return name
    }
    /// Collapses network-flap bursts into a single delayed health check.
    private var networkCheckDebounce: Task<Void, Never>?

    /// Builds the RC API client for a live mount. Injectable so tests can
    /// hand back a client on a stubbed URLProtocol session (the default
    /// constructs the real client on the shared session - identical
    /// production behavior).
    private let rcClientFactory: (Int?, RCCredentials) -> RcloneRCClient?

    /// Per-drive rclone log files (mode 600, truncated per mount session).
    /// Derived from the store's directory so test harnesses stay isolated
    /// from the real user App Support folder.
    private let logsDirectory: URL

    init(
        store: ConfigStore,
        rclone: RcloneService,
        dependencies: DependencyManager,
        rcClientFactory: @escaping (Int?, RCCredentials) -> RcloneRCClient? = { RcloneRCClient(port: $0, credentials: $1) }
    ) {
        self.store = store
        self.rclone = rclone
        self.dependencies = dependencies
        self.rcClientFactory = rcClientFactory
        let logs = store.directory.appendingPathComponent("logs", isDirectory: true)
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: logs.path)
        self.logsDirectory = logs
        // After all stored properties are initialized (Swift requires
        // this ordering before self can be captured).
        observeFinderSyncRefresh()
    }

    /// Test seam: drops the in-memory runtime/process/rc state exactly
    /// like a relaunch (the persisted config, the credential store, and
    /// the log files stay - a real relaunch does not delete logs).
    func debugResetRuntimes() {
        let ids = Set(statsPollers.keys)
            .union(exitWatchers.keys)
            .union(logTails.keys)
            .union(mountingTimers.keys)
        for id in ids {
            exitWatchers[id]?.cancel()
            exitWatchers[id] = nil
            statsPollers[id]?.cancel()
            statsPollers[id] = nil
            mountingTimers[id]?.cancel()
            mountingTimers[id] = nil
            logTails[id]?.stop()
            logTails[id] = nil
        }
        runtimes = [:]
        processes = [:]
        rcCredentials = [:]
        logBuffers = [:]
        expectedExit = []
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

        let started = Date()
        updateRuntime(id) {
            $0.phase = .mounting
            $0.mountingSince = started
            $0.mountingElapsedSeconds = 0
            $0.logTail = []
            $0.lastError = nil
            // A remount must not render the previous session's last
            // observations: without this, a mount lost to sleep or a
            // network change carries its dead cache figure and pending
            // count onto the freshly mounted row (persisting while the
            // new mount's RC transport is down). The poller's immediate
            // first tick re-populates them with live values.
            $0.cacheBytes = nil
            $0.uploadsPending = nil
        }
        logBuffers[id] = RingBuffer()
        installMountingTimer(for: id, since: started)

        // Only the process spawned by THIS call may be rolled back (or its
        // half-mount force-unmounted) in the catch below. A foreign volume
        // occupying the mount path throws before any spawn; the catch must
        // never touch it.
        var spawned: LiveProcess?

        do {
            // Stale mount check FIRST: listing a stale NFS mount point can
            // block, so never touch the path before we know the target is
            // clean (reviewer hardening). An OpenMount sibling occupying
            // the path is named explicitly - the user can fix their drive
            // settings; only a truly foreign volume gets the
            // relaunch/eject guidance.
            if await rclone.isMounted(path: drive.mountPath) {
                if let sibling = store.conflictingDrive(mountPath: drive.mountPath, excluding: drive.id) {
                    throw RcloneError.unexpectedMountState(
                        "\(sibling.name) already mounts at \(drive.mountPath). Remove and re-add this drive with a different mount folder, or unmount \(sibling.name) first."
                    )
                }
                throw RcloneError.unexpectedMountState(
                    "Something is already mounted at \(drive.mountPath). If this is a leftover \(Brand.appName) mount, relaunch the app to adopt it, or eject it in Finder."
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

            let backend = drive.backend.resolved(offersFuseEngine: dependencies.offersFuseEngine)
            let rc = RCCredentials.random()
            RCCredentialStore.record(
                driveID: drive.id, user: rc.user, password: rc.password, in: store.directory)
            let ports = PortHolder()
            let buffer = logBuffers[id] ?? RingBuffer()
            let logFile = logsDirectory.appendingPathComponent("\(drive.id.uuidString).log")

            let spawn = try await rclone.startMount(
                drive: drive, backend: backend, rc: rc, logFile: logFile,
                serverName: await resolvedServerName()
            ) { line in
                buffer.append(line)
                ports.consume(line: line)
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

            try await rclone.waitForMount(path: drive.mountPath, process: spawn.process, logFile: logFile, timeout: mountWaitTimeout)

            mountingTimers[id]?.cancel()
            mountingTimers[id] = nil
            let tail = currentLogTail(for: id)
            updateRuntime(id) {
                $0.phase = .mounted
                $0.mountingSince = nil
                $0.mountingElapsedSeconds = nil
                $0.rcPort = ports.rcPort
                $0.logTail = tail
            }
            Log.mount.info("Mounted \(drive.name, privacy: .public) at \(drive.mountPath, privacy: .public) via \(backend.rawValue)")
            installExitWatcher(for: drive)
            installStatsPoller(for: drive)
        } catch {
            RCCredentialStore.remove(driveID: id, in: store.directory)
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
            // D1: when the log carried no cause (rclone died before writing
            // anything - e.g. a missing remote section), probe the remote
            // directly: rclone's lsd stderr names the real problem.
            var message = error.localizedDescription
            if case RcloneError.mountProcessDied(let output) = error, output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if let probe = await rclone.connectionFailureReason(remote: drive.mountedRemote) {
                    message = "rclone exited before the mount completed.\n" + probe
                }
            }
            setFailed(id, message)
        }
    }

    // MARK: - Unmount

    /// - preserveMountPoint: detaches the volume with plain umount
    ///   instead of diskutil, keeping the mount point directory in place
    ///   so the following remount needs no privileged prompt. Used by
    ///   the launch reclaim and the edit-save remount; the manual
    ///   unmount keeps the diskutil behavior.
    func unmount(
        _ drive: CloudDrive,
        force: Bool = false,
        drainDeadline: TimeInterval = TimeInterval(Brand.defaultDrainDeadlineSeconds),
        preserveMountPoint: Bool = false
    ) async {
        let id = drive.id
        guard phase(for: id) == .mounted else { return }

        // Clear the poller's last upload observation: without this a
        // stale mounted-phase count would render "Waiting for N
        // uploads..." and offer the stop item during a drainless
        // unmount. The drain re-publishes its own observations.
        updateRuntime(id) { $0.phase = .unmounting; $0.uploadsPending = nil }
        expectedExit.insert(id)
        defer { expectedExit.remove(id) }

        // 0. Give rclone's VFS writeback queue time to empty first: once
        //    the volume is torn down its pending uploads are aborted.
        //    Bounded by drainDeadline; skipUploadDrain or force ends it.
        if !force {
            let pending = await drainPendingUploads(for: drive, deadline: drainDeadline)
            if pending > 0 {
                Log.mount.warning("Unmounting \(drive.name, privacy: .public) with \(pending, privacy: .public) uploads still pending in rclone; they may never reach the remote")
            }
        }

        do {
            // 1. Unmount the volume (safe order: volume first, rclone exits
            //    by itself). Graceful first; force only when asked. The
            //    preserve path detaches instead: busy volumes throw and
            //    surface through the same F1 invariant below.
            if preserveMountPoint, !force {
                try await rclone.detachVolume(at: drive.mountPath)
            } else {
                _ = try await rclone.unmountVolume(at: drive.mountPath, force: force)
            }
            if await rclone.isMounted(path: drive.mountPath) {
                if force {
                    throw RcloneError.unexpectedMountState("Force unmount did not remove \(drive.mountPath).")
                }
                throw RcloneError.unexpectedMountState(
                    "\(drive.name) is busy (files open, or uploads in flight). Close the files and try again, or use Force Unmount."
                )
            }

            // 2. Ask rclone to exit GRACEFULLY via its RC endpoint
            // (core/quit flushes the VFS cache before exiting - a kill
            // can lose the last write-back window). Then escalate only
            // if needed: LiveProcess.exitStatus(timeout:) owns the
            // ladder (SIGTERM at the deadline, 3s grace, then SIGKILL),
            // so when it returns the process has ALWAYS exited.
            if let process = processes[id] {
                if let port = runtime(for: id).rcPort, let creds = rcCredentials[id],
                   let client = rcClientFactory(port, creds) {
                    await client.quit()
                }
                _ = await process.exitStatus(timeout: 10)
            } else if let pid = runtime(for: id).pid {
                await waitForExternalExit(drive: drive, pid: pid)
            }

            cleanupAfterUnmount(drive)
            logBuffers[id] = nil
            RCCredentialStore.remove(driveID: id, in: store.directory)
            updateRuntime(id) {
                $0.phase = .unmounted
                $0.pid = nil
                $0.rcPort = nil
                $0.isExternal = false
                $0.cacheBytes = nil
                $0.uploadsPending = nil
                $0.logTail = []
                $0.lastError = nil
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
                    // The unmount attempt moved the drive through
                    // .unmounting, which the stats poller treats as
                    // terminal (it exits on any non-mounted phase, and
                    // the drain deadline alone outlives its wake
                    // interval). The drive is still live: reinstall the
                    // poller or the pending count, the queue sheet, and
                    // the cache figure freeze for the rest of the
                    // session. Cancelling first covers the fast-busy
                    // case where the old task never woke and is still
                    // running.
                    statsPollers[id]?.cancel()
                    installStatsPoller(for: drive)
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

    /// Waits for rclone's VFS writeback queue to empty before the volume
    /// is torn down. Returns the upload count still pending when it
    /// stopped waiting (0 when the queue drained or could not be
    /// observed).
    private func drainPendingUploads(for drive: CloudDrive, deadline: TimeInterval) async -> Int {
        let id = drive.id
        // A stale tap from an earlier drain must never short-circuit this
        // one; clear synchronously on drain entry before the first await.
        uploadDrainSkips.remove(id)
        guard let port = runtime(for: id).rcPort, let creds = rcCredentials[id],
              let client = rcClientFactory(port, creds),
              let pending = await client.stats()?.pendingUploads else {
            Log.mount.info("Upload queue not observable for \(drive.name, privacy: .public); unmounting without the drain")
            return 0
        }
        guard pending > 0 else { return 0 }
        let initialTail = currentLogTail(for: id)
        updateRuntime(id) {
            $0.uploadsPending = pending
            $0.logTail = initialTail.isEmpty ? $0.logTail : initialTail
        }
        defer {
            updateRuntime(id) { $0.uploadsPending = nil }
            uploadDrainSkips.remove(id)
        }
        var remaining = pending
        let limit = Date().addingTimeInterval(deadline)
        while remaining > 0, Date() < limit, !uploadDrainSkips.contains(id) {
            try? await Task.sleep(nanoseconds: drainPollIntervalNanoseconds)
            guard let stats = await client.stats(), let pending = stats.pendingUploads else { break }
            remaining = pending
            let tickTail = currentLogTail(for: id)
            updateRuntime(id) {
                $0.uploadsPending = remaining
                $0.logTail = tickTail.isEmpty ? $0.logTail : tickTail
            }
        }
        return remaining
    }

    /// Ends a running upload drain at its next check; the unmount then
    /// proceeds with the pending uploads aborted.
    func skipUploadDrain(for id: UUID) {
        uploadDrainSkips.insert(id)
    }

    func toggle(_ drive: CloudDrive) {
        if phase(for: drive.id) == .mounted {
            Task { await unmount(drive) }
        } else {
            Task { await mount(drive) }
        }
    }

    func ejectAll(drainDeadline: TimeInterval = TimeInterval(Brand.defaultDrainDeadlineSeconds)) async {
        for drive in store.drives where phase(for: drive.id) == .mounted {
            // Preserve mount points: the quit-path unmount detaches with
            // plain umount so /Volumes directories survive for the
            // relaunch's login mounts (no privileged re-creation
            // prompts after every quit-with-unmount).
            await unmount(drive, drainDeadline: drainDeadline, preserveMountPoint: true)
        }
    }

    // MARK: - Re-authorization

    /// Re-runs the browser sign-in for an OAuth drive's account and
    /// stores the fresh token in the (possibly shared) remote section -
    /// every drive on that account benefits - then remounts. For
    /// OneDrive the default drive is re-discovered and drive_id /
    /// drive_type refreshed alongside the token (rclone requires them).
    /// The OAuthService is passed in by the caller (the UI owns it).
    /// resolverSession defaults to the token-private ephemeral session;
    /// tests inject a stubbed one to drive the OneDrive drive-discovery
    /// success path without live Microsoft Graph traffic.
    func reauthorize(_ drive: CloudDrive, oauth: OAuthService, resolverSession: URLSession = AccountIdentityResolver.session) async {
        guard drive.provider.authKind == .oauth else { return }
        guard !phase(for: drive.id).isBusy else { return }

        do {
            let token = try await oauth.authorize(provider: drive.provider, rclone: rclone)
            var parameters: [String: String] = ["token": token]
            if drive.provider == .oneDrive,
               let accessToken = AccountIdentityResolver.parseAccessToken(from: token),
               let oneDrive = await AccountIdentityResolver.oneDriveDefaultDrive(accessToken: accessToken, session: resolverSession) {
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
                rclone: rclone,
                session: resolverSession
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
        guard !current.isBusy else {
            throw RcloneError.unexpectedMountState(
                "\(drive.name) is busy \(current == .mounting ? "mounting" : "unmounting"). Wait a moment and try again."
            )
        }
        if current.isMountedLike {
            await unmount(drive, force: force)
        }
        // Only force-clean a path that is actually ours: a foreign volume
        // occupying the drive's path must survive drive deletion
        // untouched, and the drive is still removed (round-3 invariant).
        if await rclone.isMounted(path: drive.mountPath) {
            // Ownership: a mounted phase, a live pid, or a RECORDED pid
            // whose exit watcher already flipped the phase (the entry
            // is still ours even in .failed).
            var ownsLiveMount = current.isMountedLike
            if !ownsLiveMount {
                let pids = await rclone.findRclonePids(drive: drive)
                ownsLiveMount = !pids.isEmpty || runtime(for: drive.id).pid != nil
            }
            if ownsLiveMount {
                _ = try? await rclone.unmountVolume(at: drive.mountPath, force: true)
                // D2: OUR mount survived the escalation ladder (stale
                // NFS entry) - refuse removal; the next same-name add
                // would fail forever otherwise. Foreign volumes never
                // reach this branch.
                if await rclone.isMounted(path: drive.mountPath) {
                    throw RcloneError.unexpectedMountState(
                        "\(drive.name) could not be fully unmounted from \(drive.mountPath) (stale mount). Eject it in Finder or restart the Mac, then remove the drive again."
                    )
                }
            }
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
        logBuffers[drive.id] = nil
        processes[drive.id] = nil
        runtimes[drive.id] = nil
        store.remove(driveID: drive.id)
    }

    // MARK: - Finder

    func openInFinder(_ drive: CloudDrive) {
        let url = URL(fileURLWithPath: drive.mountPath)
        NSWorkspace.shared.open(url)
    }

    func openFolderInFinder(_ url: URL) {
        NSWorkspace.shared.open(url)
    }

    func canRefreshFolders(_ drive: CloudDrive) -> Bool {
        activeClient(for: drive.id) != nil
    }

    /// Reloads a single mounted folder's remote listing via rclone RC
    /// `vfs/refresh`. Path derivation and disk metadata reads run off the
    /// main actor so a stale NFS mount can never block UI responsiveness.
    /// Observes the FinderSync extension's distributed notification
    /// ("Refresh with OpenMount" from Finder's right-click menu). The
    /// extension is sandboxed and cannot call the main app directly;
    /// DistributedNotificationCenter crosses that boundary.
    private func observeFinderSyncRefresh() {
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(rawValue: "org.openmount.app.refreshFolder"),
            object: nil,
            queue: .main
        ) { [weak self] notification in
            // Delivers on queue: .main (guaranteed above); assumeIsolated
            // lets the Sendable closure touch MainActor state.
            MainActor.assumeIsolated {
                guard let self,
                      let path = notification.userInfo?["path"] as? String else { return }
                self.handleFinderSyncRefresh(path: path)
            }
        }
    }

    func handleFinderSyncRefresh(path: String) {
        let folder = URL(fileURLWithPath: path)
        guard let drive = Self.driveMatchingFolder(folder, in: store.drives) else { return }
        Task {
            do {
                try await self.refreshFolder(folder, on: drive)
            } catch {
                self.reportRefreshFailure(drive, error)
            }
        }
    }

    nonisolated static func driveMatchingFolder(_ folder: URL, in drives: [CloudDrive]) -> CloudDrive? {
        drives
            .filter { relativeFolderPath(folder, mountPath: $0.mountPath) != nil }
            .max { lhs, rhs in
                mountPathComponents(lhs.mountPath).count < mountPathComponents(rhs.mountPath).count
            }
    }

    /// Guidance shown when a mounted drive has no active RC client (for
    /// example, an externally adopted mount without RC credentials). Shared
    /// with MenuBarView's pre-picker guard so both paths surface one message.
    static let refreshFoldersHint = "Eject and remount this drive in \(Brand.appName) to refresh folders."

    func refreshFolder(_ folder: URL, on drive: CloudDrive) async throws {
        guard let client = activeClient(for: drive.id) else {
            throw RcloneError.unexpectedMountState(Self.refreshFoldersHint)
        }
        let mountPath = drive.mountPath
        let driveName = drive.name
        let isNFS = runtime(for: drive.id).backend == .nfs
        guard let path = await Task.detached(priority: .userInitiated, operation: {
            Self.relativeFolderPath(folder, mountPath: mountPath)
        }).value else {
            throw RcloneError.unexpectedMountState("Choose a folder inside \(driveName).")
        }
        if isNFS && !path.isEmpty {
            let parent = path.split(separator: "/").dropLast().joined(separator: "/")
            try await client.refreshDirectory(parent)
        }
        try await client.refreshDirectory(path)
        await Task.detached(priority: .userInitiated) {
            if !path.isEmpty {
                _ = try? FileManager.default.contentsOfDirectory(atPath: folder.deletingLastPathComponent().path)
            }
            _ = try? FileManager.default.contentsOfDirectory(atPath: folder.path)
        }.value
        updateRuntime(drive.id) { $0.lastError = nil }
    }

    nonisolated static func relativeFolderPath(_ folder: URL, mountPath: String) -> String? {
        let root = mountPathComponents(mountPath)
        let target = mountPathComponents(folder.path)
        guard target.starts(with: root) else { return nil }
        return target.dropFirst(root.count).joined(separator: "/")
    }

    nonisolated private static func mountPathComponents(_ path: String) -> [String] {
        var url = URL(fileURLWithPath: RcloneService.normalizeMountPath(path)).resolvingSymlinksInPath().standardizedFileURL
        var tail: [String] = []
        while url.pathComponents.count > 1 && !FileManager.default.fileExists(atPath: url.path) {
            tail.append(url.lastPathComponent)
            url.deleteLastPathComponent()
        }
        let base = URL(fileURLWithPath: RcloneService.normalizeMountPath(url.path)).resolvingSymlinksInPath().standardizedFileURL
        return base.pathComponents + tail.reversed()
    }

    private func activeClient(for id: UUID) -> RcloneRCClient? {
        guard phase(for: id) == .mounted,
              let port = runtime(for: id).rcPort,
              let creds = rcCredentials[id] else {
            return nil
        }
        return rcClientFactory(port, creds)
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
                continue
            }
            let pids = await rclone.findRclonePids(drive: drive)
            if let pid = pids.first {
                // Full-feature adoption: parse the RC port from the log
                // file, load the persisted credentials, and verify the RC
                // actually answers. When every leg checks out, stats,
                // health checks, the upload drain, and the graceful quit
                // all work on a mount this process did not spawn.
                let logFile = logsDirectory.appendingPathComponent("\(drive.id.uuidString).log")
                let logText = RcloneService.readLogFile(logFile)
                let port = logText
                    .split(separator: "\n")
                    .lazy
                    .compactMap { RcloneService.parseRCPort(line: String($0)) }
                    .first
                let stored = RCCredentialStore.load(from: store.directory)[drive.id]
                let creds = stored.map { RCCredentials(user: $0.user, password: $0.password) }
                var reachable = false
                if let port, let creds, let client = rcClientFactory(port, creds) {
                    reachable = await client.stats() != nil
                }
                if let port, let creds, reachable {
                    updateRuntime(drive.id) {
                        $0.phase = .mounted
                        $0.pid = pid
                        $0.backend = drive.backend.resolved(offersFuseEngine: dependencies.offersFuseEngine)
                        $0.isExternal = true
                        $0.rcPort = port
                        $0.logTail = Self.tailLines(from: logText)
                    }
                    rcCredentials[drive.id] = creds
                    installStatsPoller(for: drive)
                    Log.mount.info("Adopted existing mount for \(drive.name, privacy: .public) (pid \(pid), RC \(port))")
                } else {
                    // Dark mount: still serving files but unmanageable (no
                    // stats, no health check, no graceful quit) - the
                    // zombie-mount state. Remount to restore control
                    // instead of adopting it blind.
                    Log.mount.info(
                        "Reclaiming unmanaged mount for \(drive.name, privacy: .public) (pid \(pid), RC unreachable); remounting it"
                    )
                    updateRuntime(drive.id) {
                        $0.phase = .mounted
                        $0.pid = pid
                        $0.isExternal = true
                    }
                    await unmount(drive, preserveMountPoint: true)
                    await mount(drive)
                }
            } else {
                setFailed(
                    drive.id,
                    "\(drive.mountPath) is occupied by a volume that is not an \(Brand.appName) mount. Eject it in Finder (or remove the directory) and mount \(drive.name) again."
                )
            }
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

    private var lastConnectivity: DriveConnectivity = .unknown

    func handleNetworkChange(online: Bool) {
        networkOnline = online
        let connectivity: DriveConnectivity = online ? .online : .offline
        lastConnectivity = connectivity
        for id in runtimes.keys {
            runtimes[id]?.connectivity = connectivity
        }
        networkCheckDebounce?.cancel()
        guard online, store.settings.remountOnWake else { return }
        Log.mount.info("Network path is back; re-checking mounts after the settle window")
        // A Wi-Fi/tailnet flap is up-down-up within seconds. Each
        // transition used to spawn a health pass immediately; a burst
        // stacked passes and mount-table execs. The debounce collapses
        // any burst into ONE check once the path has been stable for
        // 5 s.
        networkCheckDebounce = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.healthCheck()
        }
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
                } else if let pid = runtime(for: id).pid {
                    // Adopted session (the app restarted since the mount):
                    // no owned process handle, but the pid is recorded.
                    // Reap it before the remount spawns its replacement,
                    // or the old rclone is orphaned: alive, serving
                    // nothing, and sharing the drive's cache directory
                    // with the new process. On 13 Dec 2026 three such
                    // orphans had accumulated on a live machine after a
                    // network flap and two app restarts. Same
                    // ownership-verified SIGTERM/SIGKILL escalation as
                    // the unmount path uses for adopted sessions.
                    await waitForExternalExit(drive: drive, pid: pid)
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
            }
            // Survivors are left alone on purpose: the old code fired a
            // whole-directory-cache refresh here (vfs/refresh with no
            // dir walks the ENTIRE remote tree - minutes on a real
            // Google Drive). While that ran, the dir-cache locks
            // stalled NFS metadata ops and the client retransmit
            // storm surfaced as "server connections interrupted".
            // Listing drift self-heals via the 30-minute dir-cache TTL;
            // the per-folder Refresh action covers explicit needs.
        }
    }

    /// Retires rclone processes orphaned by EARLIER sessions for
    /// configured drives whose mounts are not live: reparented to
    /// launchd (ppid 1) when the earlier app died, carrying the
    /// drive's argv signature, with no owned process handle and the
    /// drive not busy mounting. v0.6.0 and earlier could leak these
    /// on remounts (the health check now reaps its own), but that
    /// fix does not sweep what already leaked, so this runs once at
    /// startup: strays retire instead of requiring every upgrading
    /// user to reboot.
    ///
    /// Scope: only drives whose mount is dead are swept. A stray
    /// coexisting with a live replacement server (the drive stayed
    /// mounted across the upgrade) is skipped with its drive and
    /// needs an eject plus relaunch, and strays for drives no longer
    /// configured are never touched.
    ///
    /// Safety: fails closed (an unreadable mount table sweeps
    /// nothing), and every precondition is re-verified immediately
    /// before each signal, so a mount that goes live mid-sweep
    /// rescues its server.
    func sweepOrphanedHelpers() async {
        guard let table = await rclone.mountTableChecked() else {
            Log.mount.info("Skipping the orphan sweep: the mount table could not be read")
            return
        }
        for drive in store.drives {
            // Busy or owned (mounted, mounting, or unmounting): the
            // session machinery owns this drive's lifecycle.
            guard phase(for: drive.id) == .unmounted, processes[drive.id] == nil else { continue }
            // Live mount: reconcileAtLaunch already adopted it.
            if Self.isLiveMount(table, path: drive.mountPath) { continue }
            for pid in await rclone.findRclonePids(drive: drive) {
                await reapOrphanedHelper(drive: drive, pid: pid)
            }
        }
    }

    /// Whether the table shows a live mount at the path (raw or
    /// symlink-normalized, matching isMounted's comparison).
    private nonisolated static func isLiveMount(_ table: [MountEntry], path: String) -> Bool {
        let normalized = RcloneService.normalizeMountPath(path)
        return table.contains { $0.mountPoint == path || $0.mountPoint == normalized }
    }

    /// The sweep's reap ladder: verify every precondition, SIGTERM,
    /// 3 s grace, re-verify, SIGKILL. Deliberately NOT the unmount
    /// path's waitForExternalExit: that ladder grants a 10 s
    /// natural-exit window because a draining rclone may quit on its
    /// own, while the sweep's target serves nothing and never
    /// self-exits - waiting would only stall startup.
    private func reapOrphanedHelper(drive: CloudDrive, pid: Int32) async {
        // All preconditions, re-verified at signal time: the drive
        // stayed idle, the process stayed a launchd orphan, the mount
        // stayed dead (a checked read - an unreadable table rescues
        // the process, never condemns it), and the pid still carries
        // this drive's signature (pid recycling defense).
        func sweepable() async -> Bool {
            guard phase(for: drive.id) == .unmounted, processes[drive.id] == nil else { return false }
            guard await rclone.isOrphan(pid: pid) else { return false }
            guard let table = await rclone.mountTableChecked() else { return false }
            return !Self.isLiveMount(table, path: drive.mountPath)
        }
        guard await sweepable(), (await rclone.findRclonePids(drive: drive)).contains(pid) else { return }
        Log.mount.info(
            "Retiring orphaned rclone for \(drive.name, privacy: .public) (pid \(pid)) left by an earlier session"
        )
        Shell.signal(pid: pid, SIGTERM)
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if !Shell.processAlive(pid: pid) { return }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        guard await sweepable(), (await rclone.findRclonePids(drive: drive)).contains(pid) else { return }
        Shell.signal(pid: pid, SIGKILL)
    }

    // MARK: - Mount points

    /// Mount points must exist and be empty. /Volumes is root-owned, so the
    /// first mount of each drive shows ONE administrator password dialog
    /// (mkdir + chown). The directory is kept after unmount so the prompt
    /// never repeats.
    func ensureMountPoint(at path: String) async throws {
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
        try await PrivilegedRunner.run(
            command,
            osascriptPath: rclone.binaries.osascript,
            promptsAllowed: promptsForAdministrator
        )
        guard fm.fileExists(atPath: path) else {
            throw RcloneError.unexpectedMountState("The mount point at \(path) could not be created.")
        }
    }

    /// Remove mount point directories outside /Volumes after unmount (they
    /// are user-created, so no admin prompt is needed to recreate them).
    private func removeMountPointIfCustom(_ drive: CloudDrive) {
        guard !drive.mountPath.hasPrefix("/Volumes/") else { return }
        let fm = FileManager.default
        if fm.fileExists(atPath: drive.mountPath) {
            try? fm.removeItem(atPath: drive.mountPath)
        }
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
            // Detach from the watcher registry BEFORE stopping the
            // drive's other watchers: stopWatchers cancels
            // exitWatchers[id], and this task IS exitWatchers[id].
            // Self-cancelling here would run the cleanup below in a
            // cancelled task, where waitForEOF aborts its pipe drain
            // on the first poll (an empty-but-successful probe then
            // reads as "nothing mounted" and skips the cleanup) and
            // awaitWithTimeout loses its deadline entirely (a wedged
            // subprocess would hang the watcher forever). The task
            // completes itself after setFailed; the registry slot is
            // free for a remount's fresh watcher.
            self.exitWatchers[id] = nil
            self.stopWatchers(id)
            // A dead NFS server leaves a stale mount entry; clean it up.
            // The gate fails closed: an unreadable table (nil) may not
            // read as "not mounted" - the tolerant form's conflation
            // skips the stale-entry cleanup exactly when the machine is
            // too loaded to answer the probe (the observed exit-watcher
            // flake, reproduced as a deterministic test). When the table
            // cannot be verified, attempt the force-unmount anyway:
            // diskutil on a path with no mount fails harmlessly and the
            // error is swallowed, while a skipped cleanup leaves a dead
            // server's volume hanging with no remaining cleanup path.
            let table = await self.rclone.mountTableChecked()
            // A remount in the cleanup window spawns a new server for
            // this drive; the table's live entry then belongs to the
            // NEW mount, and the force-unmount would kill it (and
            // setFailed would clobber the healthy phase). Re-verify
            // ownership before acting - the sweep's per-signal
            // discipline: a drive with a live owner is never the
            // watcher's to clean.
            guard self.processes[id] == nil else { return }
            let staleEntry: Bool
            if let table {
                staleEntry = Self.isLiveMount(table, path: drive.mountPath)
            } else {
                staleEntry = true
            }
            if staleEntry {
                _ = try? await self.rclone.unmountVolume(at: drive.mountPath, force: true)
            }
            self.setFailed(id, "rclone exited unexpectedly (code \(code)). \(drive.name) was unmounted.")
        }
    }

    /// Ticks mountingElapsedSeconds once per interval while the drive is in
    /// .mounting so SwiftUI re-renders DriveStatusText's elapsed timer.
    private func installMountingTimer(for id: UUID, since: Date) {
        mountingTimers[id]?.cancel()
        let interval = mountingTickIntervalNanoseconds
        mountingTimers[id] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: interval)
                guard let self, !Task.isCancelled, self.phase(for: id) == .mounting else { break }
                let elapsed = max(0, Int(Date().timeIntervalSince(since)))
                self.updateRuntime(id) { $0.mountingElapsedSeconds = elapsed }
            }
        }
    }

    /// Polls vfs/stats for cache usage while mounted. Transport failures
    /// (offline) are silently ignored.
    private func installStatsPoller(for drive: CloudDrive) {
        let id = drive.id
        guard let port = runtime(for: id).rcPort, let creds = rcCredentials[id],
              let client = rcClientFactory(port, creds) else { return }
        let pollInterval = statsPollIntervalNanoseconds
        statsPollers[id] = Task { [weak self] in
            // First tick immediately: the cache usage is shown as soon
            // as the drive mounts, not 20 s later.
            var first = true
            while !Task.isCancelled {
                if first {
                    first = false
                } else {
                    try? await Task.sleep(nanoseconds: pollInterval)
                }
                guard let self, self.phase(for: id) == .mounted else { return }
                if let stats = await client.stats() {
                    let tail = self.currentLogTail(for: id)
                    self.updateRuntime(id) {
                        $0.cacheBytes = stats.diskCache?.bytesUsed
                        $0.uploadsPending = stats.pendingUploads
                        $0.logTail = tail.isEmpty ? $0.logTail : tail
                    }
                }
            }
        }
    }

    private func stopWatchers(_ id: UUID) {
        exitWatchers[id]?.cancel()
        exitWatchers[id] = nil
        statsPollers[id]?.cancel()
        statsPollers[id] = nil
        mountingTimers[id]?.cancel()
        mountingTimers[id] = nil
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
        var runtime = runtimes[id] ?? DriveRuntime(connectivity: lastConnectivity)
        mutate(&runtime)
        runtimes[id] = runtime
    }

    func refreshLogTail(for id: UUID) {
        let tail = currentLogTail(for: id)
        guard !tail.isEmpty else { return }
        updateRuntime(id) { $0.logTail = tail }
    }

    private func currentLogTail(for id: UUID) -> [String] {
        if let buffer = logBuffers[id] {
            return buffer.snapshot
        }
        let logFile = logsDirectory.appendingPathComponent("\(id.uuidString).log")
        return Self.tailLines(from: RcloneService.readLogFile(logFile))
    }

    private static func tailLines(from text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: true)
            .suffix(400)
            .map(String.init)
    }

    private func setFailed(_ id: UUID, _ message: String) {
        mountingTimers[id]?.cancel()
        mountingTimers[id] = nil
        let logTail = currentLogTail(for: id)
        updateRuntime(id) {
            $0.phase = .failed(message)
            $0.mountingSince = nil
            $0.mountingElapsedSeconds = nil
            $0.logTail = logTail.isEmpty ? $0.logTail : logTail
        }
        Log.mount.error("Drive \(id.uuidString, privacy: .public) failed: \(message, privacy: .public)")
    }

    /// Surfaces a removal failure on the row (the alert's Task cannot
    /// set phase directly).
    func reportRemovalFailure(_ drive: CloudDrive, _ error: Error) {
        setFailed(drive.id, error.localizedDescription)
    }

    /// Surfaces a folder-refresh failure as a mounted warning without
    /// altering non-mounted phases (e.g. .unmounting or .unmounted) so a
    /// late refresh never clobbers an unmount in progress.
    func reportRefreshFailure(_ drive: CloudDrive, _ error: Error) {
        let message = error.localizedDescription
        Log.mount.warning("Folder refresh failed for \(drive.name, privacy: .public): \(message, privacy: .public)")
        guard phase(for: drive.id) == .mounted else { return }
        updateRuntime(drive.id) { $0.lastError = message }
    }
}

/// The branded NFS server name. macOS shows the mount spec's host in
/// Finder (Get Info, eject dialogs); rclone's nfsmount hardcodes
/// "localhost" there, so OpenMount mounts through an /etc/hosts alias
/// instead - the same trick FUSE-T uses to appear as "fuse-t".
enum ServerHostsAlias {
    static let alias = Brand.nfsServerName
    static let hostsPath = "/etc/hosts"

    /// True when the alias already resolves (probe without prompting).
    /// The hosts path is injectable so tests exercise both branches
    /// hermetically (the real /etc/hosts is machine-dependent).
    static func present(hostsPath: String = hostsPath) -> Bool {
        guard let text = try? String(contentsOfFile: hostsPath, encoding: .utf8) else {
            return false
        }
        return text.split(separator: "\n").contains { line in
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            return parts.count >= 2 && parts[0] == "127.0.0.1" && parts[1] == alias
        }
    }

    /// Ensures the alias exists (one privileged append; declining or
    /// failing falls back gracefully) and returns the name to mount with.
    static func ensure(
        osascriptPath: String,
        hostsPath: String = hostsPath,
        promptsAllowed: Bool = Brand.promptsForAdministrator
    ) async -> String {
        if present(hostsPath: hostsPath) { return alias }
        let line = "127.0.0.1\t\(alias)"
        // printf's \n ESCAPE (two characters), never a raw newline: a
        // raw newline cannot survive the AppleScript string quoting that
        // PrivilegedRunner wraps the command in.
        let command = "printf "
            + PrivilegedRunner.shEscaped(line + "\\n")
            + " >> "
            + PrivilegedRunner.shEscaped(hostsPath)
        do {
            try await PrivilegedRunner.run(
                command,
                osascriptPath: osascriptPath,
                promptsAllowed: promptsAllowed
            )
        } catch {
            Log.mount.info(
                "The \(alias, privacy: .public) hosts alias was not added (\(error.localizedDescription, privacy: .public)); mounting as localhost"
            )
            return "localhost"
        }
        return present(hostsPath: hostsPath) ? alias : "localhost"
    }
}
