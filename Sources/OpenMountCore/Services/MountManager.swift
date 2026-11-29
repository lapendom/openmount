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
/// - rclone processes intentionally survive app termination; the next launch
///   adopts them (reconcileAtLaunch).
@MainActor
final class MountManager: ObservableObject {
    @Published private(set) var runtimes: [UUID: DriveRuntime] = [:]
    @Published private(set) var networkOnline = true

    private let store: ConfigStore
    private let rclone: RcloneService
    private let dependencies: DependencyManager

    private var processes: [UUID: LiveProcess] = [:]
    private var rcCredentials: [UUID: RCCredentials] = [:]
    private var logBuffers: [UUID: RingBuffer] = [:]
    private var expectedExit: Set<UUID> = []
    private var exitWatchers: [UUID: Task<Void, Never>] = [:]
    private var statsPollers: [UUID: Task<Void, Never>] = [:]

    init(store: ConfigStore, rclone: RcloneService, dependencies: DependencyManager) {
        self.store = store
        self.rclone = rclone
        self.dependencies = dependencies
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

        updateRuntime(id) { $0.phase = .mounting; $0.logTail = [] }
        logBuffers[id] = RingBuffer()

        do {
            let backend = drive.backend.resolved
            try await ensureMountPoint(at: drive.mountPath)

            if await rclone.isMounted(path: drive.mountPath) {
                throw RcloneError.unexpectedMountState(
                    "Something is already mounted at \(drive.mountPath). If this is a leftover OpenMount mount, relaunch the app to adopt it, or eject it in Finder."
                )
            }

            let rc = RCCredentials.random()
            let ports = PortHolder()
            let buffer = logBuffers[id] ?? RingBuffer()
            let process = try rclone.startMountProcess(drive: drive, backend: backend, rc: rc) { line in
                buffer.append(line)
                ports.consume(line: line)
            }
            processes[id] = process
            rcCredentials[id] = rc
            updateRuntime(id) {
                $0.pid = process.pid
                $0.backend = backend
                $0.isExternal = false
            }

            try await rclone.waitForMount(path: drive.mountPath, process: process, timeout: 30)

            updateRuntime(id) {
                $0.phase = .mounted
                $0.startedAt = Date()
                $0.rcPort = ports.rcPort
            }
            Log.mount.info("Mounted \(drive.name, privacy: .public) at \(drive.mountPath, privacy: .public) via \(backend.rawValue)")

            installExitWatcher(for: drive)
            installStatsPoller(for: drive)
        } catch {
            // Roll back the half-started mount.
            if let process = processes[id] {
                process.terminate()
                _ = await process.exitStatus(timeout: 5)
                processes[id] = nil
            }
            // The mount may have appeared between the timeout and the kill;
            // a terminated rclone with a live NFS mount leaves a stale entry.
            if await rclone.isMounted(path: drive.mountPath) {
                _ = try? await rclone.unmountVolume(at: drive.mountPath, force: true)
            }
            rcCredentials[id] = nil
            stopWatchers(id)
            setFailed(id, error.localizedDescription)
        }
    }

    // MARK: - Unmount

    func unmount(_ drive: CloudDrive, force: Bool = false) async {
        let id = drive.id
        guard phase(for: id) == .mounted else { return }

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
                await waitForExternalExit(pid: pid)
            }

            stopWatchers(id)
            processes[id] = nil
            rcCredentials[id] = nil
            updateRuntime(id) {
                $0.phase = .unmounted
                $0.pid = nil
                $0.rcPort = nil
                $0.isExternal = false
                $0.cacheBytes = nil
            }
            removeMountPointIfCustom(drive)
        } catch {
            let stillMounted = await rclone.isMounted(path: drive.mountPath)
            if stillMounted {
                updateRuntime(id) { $0.phase = .mounted }
                setFailed(id, error.localizedDescription)
            } else {
                stopWatchers(id)
                processes[id] = nil
                setFailed(id, error.localizedDescription)
            }
        }
    }

    func toggle(_ drive: CloudDrive) {
        if phase(for: drive.id) == .mounted {
            Task { await unmount(drive) }
        } else {
            Task { await mount(drive) }
        }
    }

    func ejectAll() async {
        for drive in store.drives where phase(for: drive.id) == .mounted {
            await unmount(drive)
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
        if await rclone.isMounted(path: drive.mountPath) {
            _ = try? await rclone.unmountVolume(at: drive.mountPath, force: true)
        }
        try await rclone.configDelete(name: drive.remoteName)
        if let cryptRemote = drive.cryptRemoteName {
            try? await rclone.configDelete(name: cryptRemote)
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

    // MARK: - Launch reconciliation

    /// Adopts mounts that survived the app: entries in the mount table get
    /// marked mounted; their rclone pids (found via pgrep on our config path
    /// + mount point) are recorded for clean unmounts.
    func reconcileAtLaunch() async {
        let table = await rclone.mountTable()
        for drive in store.drives {
            let normalized = RcloneService.normalizeMountPath(drive.mountPath)
            guard table.contains(where: { $0.mountPoint == drive.mountPath || $0.mountPoint == normalized }) else {
                continue
            }
            let pids = await rclone.findRclonePids(configPath: rclone.configURL.path, mountPath: drive.mountPath)
            updateRuntime(drive.id) {
                $0.phase = .mounted
                $0.pid = pids.first
                $0.isExternal = true
                $0.startedAt = Date()
            }
            Log.mount.info("Adopted existing mount for \(drive.name, privacy: .public) (pid \(pids.first ?? 0))")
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
    private func healthCheck() async {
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
            self.stopWatchers(id)
            // A dead NFS server leaves a stale mount entry; clean it up.
            if await self.rclone.isMounted(path: drive.mountPath) {
                _ = try? await self.rclone.unmountVolume(at: drive.mountPath, force: true)
            }
            self.setFailed(id, "rclone exited unexpectedly (code \(code)). \(drive.name) was unmounted.")
        }
    }

    /// Polls vfs/stats for cache usage while mounted. Transport failures
    /// (offline) are silently ignored.
    private func installStatsPoller(for drive: CloudDrive) {
        let id = drive.id
        guard let port = runtime(for: id).rcPort, let creds = rcCredentials[id],
              let client = RcloneRCClient(port: port, credentials: creds) else { return }
        statsPollers[id] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard let self, self.phase(for: id) == .mounted else { return }
                if let stats = await client.stats() {
                    self.updateRuntime(id) { $0.cacheBytes = stats.diskCache?.bytesUsed }
                }
            }
        }
    }

    private func stopWatchers(_ id: UUID) {
        exitWatchers[id]?.cancel()
        exitWatchers[id] = nil
        statsPollers[id]?.cancel()
        statsPollers[id] = nil
    }

    /// Waits for an adopted (not owned) pid to exit after unmount, then
    /// escalates to SIGTERM/SIGKILL.
    private func waitForExternalExit(pid: Int32) async {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if !Shell.processAlive(pid: pid) { return }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        Shell.signal(pid: pid, SIGTERM)
        let killDeadline = Date().addingTimeInterval(3)
        while Date() < killDeadline {
            if !Shell.processAlive(pid: pid) { return }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        Shell.signal(pid: pid, SIGKILL)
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
