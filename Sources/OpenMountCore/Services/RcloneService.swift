// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Foundation
import Darwin

// MARK: - Remote-control credentials

/// Random per-mount credentials for the rclone RC loopback server, so no
/// other local process can drive our mount's API.
struct RCCredentials: Equatable {
    let user: String
    let password: String

    static func random() -> RCCredentials {
        RCCredentials(user: randomHex(), password: randomHex())
    }

    private static func randomHex() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        let result = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if result != errSecSuccess {
            // SecRandom failure is practically unheard of; UUID fallback keeps
            // entropy reasonable for a loopback-only credential.
            return UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - RC API client

enum RcloneError: LocalizedError {
    case binaryMissing
    case configWriteFailed(remote: String, output: String)
    case connectionFailed(remote: String, output: String)
    case mountProcessDied(output: String)
    case mountTimeout(path: String)
    case unexpectedMountState(String)
    case rcTransport(String)

    var errorDescription: String? {
        switch self {
        case .binaryMissing:
            return "rclone is not installed. Open Settings to install or locate it."
        case .configWriteFailed(let remote, let output):
            return "Could not save the rclone remote \(remote): \(RcloneError.tail(of: output))"
        case .connectionFailed(_, let output):
            let failure = RcloneService.failureSummary(fromLog: output, lines: 2)
            let fallback = output.split(whereSeparator: \.isNewline).map(String.init).last {
                LogRedaction.isSafe(line: $0) && !$0.contains("NOTICE:")
            }
            let detail = failure.isEmpty ? (fallback ?? "rclone exited without an error message.") : failure
            return "Connection test failed: \(detail)"
        case .mountProcessDied(let output):
            let tail = RcloneError.tail(of: output, lines: 2)
            return tail.isEmpty
                ? "rclone exited before the mount completed."
                : "Mount failed: \(tail)"
        case .mountTimeout(let path):
            return "Timed out waiting for the mount to appear at \(path)."
        case .unexpectedMountState(let message):
            return message
        case .rcTransport(let message):
            return message
        }
    }

    static func tail(of output: String, lines: Int = 8) -> String {
        let split = output.split(separator: "\n", omittingEmptySubsequences: true)
        return split.suffix(lines).joined(separator: "\n")
    }
}

/// Minimal JSON POST client for a running rclone's remote-control API.
struct MountSpawn {
        let process: LiveProcess
        let logTail: LogFileTail
        let logFile: URL
    }

struct RcloneRCClient {
    let port: Int
    let credentials: RCCredentials
    /// Injectable so tests can stub HTTP with a URLProtocol session.
    let session: URLSession

    init?(port: Int?, credentials: RCCredentials, session: URLSession = .shared) {
        guard let port else { return nil }
        self.port = port
        self.credentials = credentials
        self.session = session
    }

    var baseURL: URL {
        URL(string: "http://127.0.0.1:\(port)")!
    }

    /// POSTs a JSON object (empty by default) and decodes the JSON response into D.
    func post<D: Decodable>(
        _ endpoint: String,
        body: [String: String] = [:],
        as type: D.Type,
        timeout: TimeInterval = 4
    ) async throws -> D {
        try await post(endpoint, requestBody: JSONEncoder().encode(body), as: type, timeout: timeout)
    }

    func post<D: Decodable>(
        _ endpoint: String,
        requestBody: Data,
        as type: D.Type,
        timeout: TimeInterval = 4
    ) async throws -> D {
        var request = URLRequest(url: baseURL.appendingPathComponent(endpoint))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let raw = "\(credentials.user):\(credentials.password)".data(using: .utf8) ?? Data()
        request.setValue("Basic \(raw.base64EncodedString())", forHTTPHeaderField: "Authorization")
        request.httpBody = requestBody

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw RcloneError.rcTransport("Invalid response from rclone rc")
        }
        guard (200..<300).contains(http.statusCode) else {
            // rclone's RC error responses carry {"error": "..."} with the
            // actual reason (e.g. which config parameter was rejected).
            // Surface it, redaction-filtered, instead of a bare status code.
            let reason = Self.rcErrorBody(from: data)
            let detail = reason.map { ": \($0)" } ?? ""
            throw RcloneError.rcTransport("rclone rc returned HTTP \(http.statusCode) for \(endpoint)\(detail)")
        }
        do {
            return try JSONDecoder().decode(D.self, from: data)
        } catch {
            throw RcloneError.rcTransport("Unreadable response from rclone rc for \(endpoint)")
        }
    }

    /// Extracts rclone's {"error": "..."} message from a non-2xx RC
    /// response body, filtered through the log redaction rules. Returns
    /// nil when the body is not the expected shape or fails redaction.
    private static func rcErrorBody(from data: Data) -> String? {
        struct RCErrorReply: Decodable {
            let error: String?
        }
        guard let reply = try? JSONDecoder().decode(RCErrorReply.self, from: data),
              let message = reply.error,
              !message.isEmpty,
              LogRedaction.isSafe(line: message) else { return nil }
        return message
    }

    func stats() async -> VFSStats? {
        try? await post("vfs/stats", as: VFSStats.self)
    }

    /// Re-reads one directory's remote listing without touching the
    /// write-back cache. Pass "" to refresh the mount root.
    func refreshDirectory(_ path: String) async throws {
        let reply = try await post(
            "vfs/refresh",
            body: path.isEmpty ? [:] : ["dir": path],
            as: VFSRefreshReply.self,
            timeout: 30
        )
        try reply.checkDirectory(path)
    }

    /// Emergency graceful stop. Only call after an unmount attempt.
    func quit() async {
        struct EmptyReply: Decodable {}
        _ = try? await post("core/quit", as: EmptyReply.self, timeout: 10)
    }
}

/// RC `vfs/refresh` returns a per-directory status map (`{"result":{"dir":"OK"}}`);
/// HTTP 200 can still carry a failure message for a missing or invalid path.
struct VFSRefreshReply: Decodable, Equatable {
    let result: [String: String]

    func checkDirectory(_ path: String) throws {
        guard let status = result[path] else {
            throw RcloneError.rcTransport("rclone did not return a refresh result for this folder.")
        }
        guard status == "OK" else {
            throw RcloneError.rcTransport(status)
        }
    }
}

/// Subset of rclone rc vfs/stats output used by the UI.
struct VFSStats: Decodable, Equatable {
    struct DiskCache: Decodable, Equatable {
        let bytesUsed: Int64?
        let uploadsInProgress: Int?
        let uploadsQueued: Int?
    }

    let diskCache: DiskCache?
    let inUse: Int?

    /// Uploads rclone has not finished sending (writeback queue). Nil when
    /// this rclone build reports neither field: "unknown", never "zero".
    /// Also nil when the sum overflows: hostile or garbage stats must
    /// fail the drain open, never trap the process.
    var pendingUploads: Int? {
        guard let diskCache else { return nil }
        switch (diskCache.uploadsQueued, diskCache.uploadsInProgress) {
        case (.some(let queued), .some(let active)):
            let (sum, overflow) = queued.addingReportingOverflow(active)
            return overflow ? nil : sum
        case (.some(let queued), nil): return queued
        case (nil, .some(let active)): return active
        case (nil, nil): return nil
        }
    }
}

/// Account identity reported by `rclone config userinfo` for backends
/// that implement it. Display metadata only - never a credential.
struct AccountIdentity: Equatable {
    let email: String?
    let name: String?

    /// Email preferred, full name as fallback, empty when neither exists.
    var label: String {
        email ?? name ?? ""
    }
}

// MARK: - RcloneService

struct RcloneConfigRequest: Encodable {
    struct Options: Encodable {
        let obscure: Bool
        let nonInteractive: Bool
        let noOutput: Bool

        init(obscure: Bool) {
            self.obscure = obscure
            self.nonInteractive = true
            self.noOutput = true
        }
    }

    let name: String
    let type: String?
    let parameters: [String: String]
    let opt: Options

    var endpoint: String { type == nil ? "config/update" : "config/create" }
}

/// Owns everything rclone: binary resolution, the app's own rclone config
/// file, remote CRUD, mount command construction, mount/unmount process
/// lifecycle, and mount-table parsing.
@MainActor
final class RcloneService: ObservableObject {
    @Published private(set) var binaryURL: URL?
    @Published private(set) var binaryVersion: String?

    /// OpenMount's own isolated rclone config (never the user's
    /// ~/.config/rclone/rclone.conf). Mode 600. Holds remotes, obscured
    /// passwords, and OAuth tokens.
    let configURL: URL

    /// System binary paths (injectable for tests; see SystemBinaries).
    let binaries: SystemBinaries
    typealias ConfigWriter = @MainActor (URL, URL, RcloneConfigRequest) async throws -> Void
    private let configWriter: ConfigWriter
    private var configurationTask: Task<Void, Error>?

    init(
        configURL: URL? = nil, binaries: SystemBinaries = .live,
        configWriter: ConfigWriter? = nil, configurationSession: URLSession? = nil
    ) {
        self.configURL = configURL ?? ConfigStore.defaultDirectory().appendingPathComponent("rclone.conf")
        self.binaries = binaries
        self.configWriter = configWriter ?? { binary, configURL, request in
            try await Self.writeConfiguration(
                binary: binary, configURL: configURL, request: request, session: configurationSession
            )
        }
        ensureConfigFile()
    }

    func updateBinary(_ url: URL?) async {
        guard let url else {
            binaryURL = nil
            binaryVersion = nil
            return
        }
        binaryURL = url
        binaryVersion = await Self.probeVersion(at: url)
    }

    func requireBinary() throws -> URL {
        guard let binaryURL else { throw RcloneError.binaryMissing }
        return binaryURL
    }

    static func probeVersion(at url: URL) async -> String? {
        guard let outcome = try? await Shell.run(url, ["version"], timeout: 15), outcome.succeeded else {
            return nil
        }
        for line in outcome.stdout.split(separator: "\n") {
            if line.hasPrefix("rclone v") {
                return String(line.dropFirst("rclone v".count)).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    private func ensureConfigFile() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: configURL.path) {
            fm.createFile(atPath: configURL.path, contents: Data())
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
    }

    // MARK: Remote CRUD (non-interactive, isolated to our config file)

    func configCreate(name: String, type: String, parameters: [String: String], obscure: Bool = false) async throws {
        let request = RcloneConfigRequest(name: name, type: type, parameters: parameters, opt: .init(obscure: obscure))
        let binary = try requireBinary()
        try await serializeConfigurationEdit {
            try await self.configWriter(binary, self.configURL, request)
        }
    }

    func configDelete(name: String) async throws {
        try await serializeConfigurationEdit {
            let outcome = try await self.runRclone(["--config", self.configURL.path, "config", "delete", name], timeout: 30)
            guard outcome.succeeded else {
                throw RcloneError.configWriteFailed(remote: name, output: outcome.stderr)
            }
        }
    }

    func configUpdate(name: String, parameters: [String: String]) async throws {
        let request = RcloneConfigRequest(name: name, type: nil, parameters: parameters, opt: .init(obscure: false))
        let binary = try requireBinary()
        try await serializeConfigurationEdit {
            try await self.configWriter(binary, self.configURL, request)
        }
    }

    private func serializeConfigurationEdit(_ edit: @escaping @MainActor () async throws -> Void) async throws {
        let previous = configurationTask
        let task = Task {
            _ = await previous?.result
            try await edit()
        }
        configurationTask = task
        try await task.value
    }

    /// Use an authenticated local RC request to keep settings out of argv.
    /// `startupPatience` is how long the writer waits for the rcd process
    /// to reach its serving line before failing; the default tolerates a
    /// loaded machine (CI runners) where process spawn plus the NOTICE
    /// line can outlive a short budget.
    private static func writeConfiguration(
        binary: URL, configURL: URL, request: RcloneConfigRequest, session: URLSession?,
        startupPatience: TimeInterval = 30
    ) async throws {
        let credentials = RCCredentials.random()
        let server = try LiveProcess(
            program: binary,
            arguments: ["--config", configURL.path, "rcd", "--rc-addr", "127.0.0.1:0",
                        "--log-level", "NOTICE"],
            environment: ["RCLONE_RC_USER": credentials.user, "RCLONE_RC_PASS": credentials.password],
            onLine: { _ in }
        )
        defer {
            server.terminate()
            Task { _ = await server.exitStatus(timeout: 2) }
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        let clientSession = session ?? URLSession(configuration: configuration)
        defer { if session == nil { clientSession.finishTasksAndInvalidate() } }

        // 30 s, not the old 5: under CI runner load the rcd NOTICE line
        // can take several seconds to appear, and a busy host must not
        // fail a config write that succeeds on a quiet one. A dead or
        // crashing rcd still fails fast through the isRunning exit and
        // the log summary.
        let deadline = Date().addingTimeInterval(startupPatience)
        while server.isRunning && Date() < deadline {
            let port = server.stderrString().split(whereSeparator: \.isNewline)
                .compactMap { parseRCPort(line: String($0)) }.first
            if let client = RcloneRCClient(port: port, credentials: credentials, session: clientSession) {
                do {
                    struct Reply: Decodable {}
                    let body = try JSONEncoder().encode(request)
                    _ = try await client.post(request.endpoint, requestBody: body, as: Reply.self, timeout: 60)
                    return
                } catch {
                    throw RcloneError.configWriteFailed(remote: request.name, output: error.localizedDescription)
                }
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let summary = failureSummary(fromLog: server.stderrString())
        throw RcloneError.configWriteFailed(
            remote: request.name,
            output: summary.isEmpty ? "Could not start rclone's local configuration service." : summary
        )
    }

    func configDump() async throws -> [String: [String: String]] {
        let outcome = try await runRclone(["--config", configURL.path, "config", "dump"], timeout: 30)
        guard outcome.succeeded, let data = outcome.stdout.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: [String: String]] else {
            return [:]
        }
        return object
    }

    func remoteExists(name: String) async -> Bool {
        ((try? await configDump()) ?? [:])[name] != nil
    }

    /// Proves a remote works before saving it (also triggers a token refresh
    /// for OAuth remotes, which rclone writes back to the config file).
    func testConnection(remote: String) async throws {
        let outcome = try await runRclone(["--config", configURL.path, "lsd", remote, "--max-depth", "1"], timeout: 25)
        guard outcome.succeeded else {
            throw RcloneError.connectionFailed(remote: remote, output: outcome.stderr)
        }
    }

    /// The tail of a failed `lsd` on the remote, for mount failures whose
    /// log carried no cause (rclone died before logging). Redacted, short.
    func connectionFailureReason(remote: String) async -> String? {
        guard let outcome = try? await runRclone(["--config", configURL.path, "lsd", remote, "--max-depth", "1"], timeout: 15),
              !outcome.succeeded else { return nil }
        let lines = outcome.stderr
            .split(separator: "\n", omittingEmptySubsequences: true)
            .filter { !$0.hasPrefix("Usage:") && !$0.contains("Flags:") && LogRedaction.isSafe(line: String($0)) }
        guard let last = lines.last else { return nil }
        return String(last)
    }

    /// Best-effort account identity for a configured remote, via rclone's
    /// own `config userinfo`. Only some backends implement the feature
    /// (jottacloud, seafile, ...); drive/onedrive/dropbox do not - the
    /// caller falls back to the provider-native lookup and finally to a
    /// user-typed label. Never surfaces stderr, never logs the identity.
    func configUserInfo(remote: String) async -> AccountIdentity? {
        guard let outcome = try? await runRclone(["--config", configURL.path, "config", "userinfo", remote], timeout: 30),
              outcome.succeeded,
              let identity = Self.parseUserInfo(output: outcome.stdout) else {
            Log.config.info("Account identity for \(remote, privacy: .public): unavailable")
            return nil
        }
        Log.config.info("Account identity for \(remote, privacy: .public): resolved")
        return identity
    }

    // MARK: Mount command construction (pure, unit tested)

    /// Builds the exact rclone argument vector for a mount.
    ///
    /// NFS: `rclone --config <conf> nfsmount <remote> <path> ...`
    /// FUSE: `rclone --config <conf> mount <remote> <path> ...`
    ///
    /// Both run in the FOREGROUND (no --daemon): OpenMount owns the process
    /// lifecycle. Mounts log to a per-drive FILE (not pipes: a broken-pipe
    /// write after app quit kills rclone with SIGPIPE and leaves a stale
    /// NFS mount) and get their own RC server on a random loopback port.
    /// RC credentials are injected via environment variables, never argv
    /// (argv is world-readable via ps).
    nonisolated static func mountArguments(
        drive: CloudDrive,
        backend: ResolvedBackend,
        configPath: String,
        logFile: String,
        cacheDir: String
    ) -> [String] {
        var args = ["--config", configPath]
        if backend == .fuse {
            args.append("mount")
            args += [drive.mountedRemote, drive.mountPath]
            args += ["--volname", drive.name]
        } else {
            // NFS: rclone SERVES the remote and OpenMount performs the
            // mount itself. rclone's integrated nfsmount hardcodes
            // "localhost" as the server in the mount spec (Finder shows
            // it in Get Info / eject dialogs); by calling mount_nfs
            // ourselves we mount through a branded host alias instead.
            // The mount options (-o soft,timeo,...) ride on the
            // mount_nfs invocation in startMount.
            args += ["serve", "nfs", drive.mountedRemote]
            args += ["--addr", "127.0.0.1:0"]
        }

        if drive.readOnly {
            args.append("--read-only")
        }

        let vfs = drive.vfs
        args += ["--vfs-cache-mode", vfs.cacheMode.rawValue]
        if let gb = vfs.cacheMaxSizeGB {
            args += ["--vfs-cache-max-size", "\(gb)G"]
        }
        if let hours = vfs.cacheMaxAgeHours {
            args += ["--vfs-cache-max-age", "\(hours)h"]
        }
        args += ["--dir-cache-time", "\(vfs.dirCacheTimeMinutes)m"]
        args += ["--vfs-read-chunk-size", "\(vfs.readChunkSizeMB)M"]
        // Smooth browsing: let sequential reads double the chunk up to a
        // 64 MB cap, so thumbnail-sized random reads stay cheap while
        // full-file opens still stream fast.
        args += ["--vfs-read-chunk-size-limit", "64M"]
        // rclone's default 16 MB in-memory read-ahead buffer applies PER
        // OPEN FILE; Finder thumbnailing fans out over dozens of files
        // at once. 2 MB bounds that memory without hurting interactive
        // reads.
        args += ["--buffer-size", "\(Brand.defaultBufferSizeMB)M"]
        if let ahead = vfs.readAheadMB {
            args += ["--vfs-read-ahead", "\(ahead)M"]
        }
        args += ["--vfs-write-back", "\(vfs.writeBackSeconds)s"]
        if vfs.ignoreAppleXattr && backend == .fuse {
            // FUSE-only flag: `rclone serve nfs` rejects it outright
            // ("unknown flag") - the serve flow must never carry it.
            args.append("--noapplexattr")
        }

        // Per-drive cache directory: mounts of the same remote section
        // would otherwise share rclone's VFS cache.
        args += ["--cache-dir", cacheDir]

        // Extra arguments from the drive's advanced settings: placed
        // BEFORE the security-critical flags below so the app's binding
        // and auth always win (rclone uses last-wins for flags).
        let extra = Self.validatedExtraArguments(drive.extraArguments)
        if !extra.isEmpty {
            args += extra
        }

        // Security-critical flags: always last (rclone last-wins means
        // these cannot be overridden by extra arguments).
        args += ["--transfers", "4", "--checkers", "8"]
        args += ["--rc", "--rc-addr", "127.0.0.1:0"]
        args += ["--log-file", logFile]
        args += ["--log-level", "INFO"]
        return args
    }

    /// The per-drive process signature: every rclone argv carries
    /// --log-file <dir>/<drive uuid>.log, so the uuid token uniquely
    /// identifies one drive's process across BOTH argv shapes (the
    /// current "serve nfs" form and the legacy "nfsmount" form).
    /// Two drives sharing one remote and subfolder (a supported
    /// setup) can never cross-match - the former KNOWN LIMITATION,
    /// closed.
    nonisolated static func processSignature(drive: CloudDrive) -> String {
        "\(drive.id.uuidString).log"
    }

    /// The rclone command-line fragments that identify this drive's
    /// process; AND-matched in findRclonePids (a pgrep line must
    /// contain every entry). The remote anchors the cloud backend;
    /// the log-file token anchors THIS drive. The remote token
    /// matches both the current "serve nfs" shape and the legacy
    /// "nfsmount" shape (drives mounted before the branded-server
    /// update keep running under it until their next remount).
    nonisolated static func processSignatures(drive: CloudDrive) -> [String] {
        [drive.mountedRemote, processSignature(drive: drive)]
    }

    // MARK: Mount lifecycle primitives

    /// Spawns the foreground rclone mount process and starts tailing its
    /// log file. Log lines (including the RC port notice) stream into
    /// `onLine` on a background queue.
    ///
    /// The process gets null stdio on purpose: mounts must survive the
    /// app's death, and a broken-pipe log write would kill rclone
    /// (verified). RC credentials ride in the environment, not argv.
    /// The tail is opened BEFORE the spawn: a failed spawn then only stops
    /// an empty tail, never orphans a running rclone.
    /// - serverName: the host name used in the mount_nfs spec (Finder's
    ///   "Server" field). "OpenMount" when the hosts alias is in place,
    ///   "localhost" as the graceful fallback.
    func startMount(
        drive: CloudDrive,
        backend: ResolvedBackend,
        rc: RCCredentials,
        logFile: URL,
        serverName: String = "localhost",
        // A warm VFS cache (5 GB cap) delays the NFS server's start
        // well past 15 s (cache index init before the listener binds);
        // measured 20+ s on a real Google Drive mount. 60 s bounds it.
        nfsPortTimeout: TimeInterval = 60,
        onLine: @escaping @Sendable (String) -> Void
    ) async throws -> MountSpawn {
        let binary = try requireBinary()

        // Fresh, private log file per mount session.
        let fm = FileManager.default
        try? fm.removeItem(at: logFile)
        fm.createFile(atPath: logFile.path, contents: Data())
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logFile.path)

        let logTail = try LogFileTail(url: logFile, onLine: onLine)
        do {
            // Per-drive cache directory: mounts of the same remote
            // section would otherwise share rclone's VFS cache; a private
            // directory also keeps everything under the app's own
            // Application Support. Survives unmount (remount speed) and
            // dies with the drive. Excluded from Time Machine backups:
            // it is derived data (and plaintext for crypt drives).
            let cacheDir = ConfigStore.driveCacheDirectory(root: configURL.deletingLastPathComponent(), driveID: drive.id)
            try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cacheDir.path)
            // Derived data (and plaintext for crypt drives): keep Time
            // Machine out of the cache.
            try? (cacheDir as NSURL).setResourceValues([.isExcludedFromBackupKey: true])
            let args = Self.mountArguments(drive: drive, backend: backend, configPath: configURL.path, logFile: logFile.path, cacheDir: cacheDir.path)
            let environment = ["RCLONE_RC_USER": rc.user, "RCLONE_RC_PASS": rc.password]
            Log.mount.info("Spawning rclone \(backend.rawValue) mount for \(drive.name, privacy: .public)")
            let process = try LiveProcess(program: binary, arguments: args, environment: environment)
            if backend == .nfs {
                // Serve-and-mount: wait for rclone's NFS notice, then
                // perform the mount ourselves so the spec carries the
                // branded server name (rclone's nfsmount hardcodes
                // "localhost").
                let port = try await waitForNFSPort(logFile: logFile, process: process, timeout: nfsPortTimeout)
                try await mountNFSShare(
                    drive: drive, port: port, serverName: serverName)
            }
            return MountSpawn(process: process, logTail: logTail, logFile: logFile)
        } catch {
            logTail.stop()
            throw error
        }
    }

    /// Polls the mount log until rclone reports the NFS server port;
    /// fails fast (with the log tail) if the process dies first.
    private func waitForNFSPort(logFile: URL, process: LiveProcess, timeout: TimeInterval) async throws -> Int {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !process.isRunning {
                throw RcloneError.mountProcessDied(
                    output: Self.failureSummary(fromLog: Self.readLogFile(logFile)))
            }
            let text = Self.readLogFile(logFile)
            for line in text.split(separator: "\n") {
                if let port = Self.parseNFSPort(line: String(line)) {
                    return port
                }
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let summary = Self.failureSummary(fromLog: Self.readLogFile(logFile))
        throw RcloneError.unexpectedMountState(
            "rclone did not start its NFS server within \(Int(timeout)) s.\(summary.isEmpty ? "" : "\n" + summary)")
    }

    /// Mounts the served share with the branded server spec. The kernel
    /// mount options (patient soft mounts) ride here, not on rclone.
    private func mountNFSShare(drive: CloudDrive, port: Int, serverName: String) async throws {
        let spec = "\(serverName):/"
        let arguments = [
            "-o", "port=\(port)",
            "-o", "mountport=\(port)",
            "-o", "tcp",
            "-o", "soft,timeo=\(Brand.defaultNFSTimeoutSeconds * 10),retrans=\(Brand.defaultNFSRetrans)",
            spec,
            drive.mountPath,
        ]
        let outcome = try await Shell.run(binaries.mountNfs, arguments, timeout: 15)
        guard outcome.succeeded else {
            throw RcloneError.unexpectedMountState(
                "Could not mount \(spec) at \(drive.mountPath): \(RcloneError.tail(of: outcome.stderr, lines: 3))")
        }
        Log.mount.info("Mounted \(spec, privacy: .public) at \(drive.mountPath, privacy: .public) (NFS port \(port, privacy: .public))")
    }

    /// Waits until the mount appears in the macOS mount table. Fails fast
    /// when the process dies first; the failure carries the REAL rclone
    /// cause, extracted from the mount's log file (the process stdio is
    /// null by design - F2 invariant - so the log file is the only
    /// source). On timeout the log summary is attached too: a mount that
    /// never appears is almost always an auth/provider error rclone is
    /// retrying, and the log names it.
    func waitForMount(path: String, process: LiveProcess, logFile: URL, timeout: TimeInterval) async throws {
        let normalized = Self.normalizeMountPath(path)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !process.isRunning {
                throw RcloneError.mountProcessDied(output: Self.failureSummary(fromLog: Self.readLogFile(logFile)))
            }
            if await isMountedRaw(path) { return }
            if await isMountedRaw(normalized) { return }
            try await Task.sleep(nanoseconds: 400_000_000)
        }
        let summary = Self.failureSummary(fromLog: Self.readLogFile(logFile))
        throw RcloneError.unexpectedMountState(
            "Timed out waiting for the mount to appear at \(path).\(summary.isEmpty ? "" : "\n" + summary)"
        )
    }

    /// Reads whatever the mount has written to its log file so far.
    nonisolated static func readLogFile(_ url: URL) -> String {
        (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    /// Extracts the meaningful failure lines from an rclone log: the
    /// last few ERROR / CRITICAL / fatal lines, timestamps stripped,
    /// unsafe (token- or paste-shaped) lines dropped. Empty when the
    /// log carries no error lines.
    nonisolated static func failureSummary(fromLog log: String, lines: Int = 3) -> String {
        var kept: [String] = []
        for rawLine in log.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            guard line.contains("ERROR") || line.contains("CRITICAL") || line.contains("Fatal error") else { continue }
            guard LogRedaction.isSafe(line: line) else { continue }
            kept.append(Self.stripLogTimestamp(line))
        }
        return kept.suffix(lines).joined(separator: "\n")
    }

    /// `2026/12/01 09:00:01 ERROR : msg` -> `ERROR : msg`.
    nonisolated static func stripLogTimestamp(_ line: String) -> String {
        let pattern = "^\\d{4}/\\d{2}/\\d{2} \\d{2}:\\d{2}:\\d{2}\\.?\\d* "
        if let range = line.range(of: pattern, options: .regularExpression) {
            return String(line[range.upperBound...])
        }
        return line
    }

    // MARK: Unmount + mount table

    /// `diskutil unmount [force]`. The SAFE order (verified): unmount the
    /// volume first; rclone exits by itself once the mount is gone. Killing
    /// rclone while still mounted leaves a stale NFS mount.
    /// Unmounts the volume WITHOUT removing the mount point directory.
    /// diskutil deletes the mount point it unmounts; for /Volumes paths a
    /// deleted mount point forces a privileged re-creation (the admin
    /// password prompt) on the next mount. Plain umount keeps the
    /// directory, so an immediate remount - launch reclaim, edit-save -
    /// never prompts. Throws on failure (busy volume); the caller owns
    /// the policy.
    func detachVolume(at path: String) async throws {
        let normalized = Self.normalizeMountPath(path)
        let outcome = try await Shell.run(binaries.umount, [normalized], timeout: 15)
        if outcome.succeeded {
            Log.mount.info("Detached \(path, privacy: .public) (mount point preserved)")
            return
        }
        throw RcloneError.unexpectedMountState(
            "Could not unmount \(path): \(RcloneError.tail(of: outcome.stderr, lines: 2))")
    }

    func unmountVolume(at path: String, force: Bool) async throws -> String {
        let arguments = force ? ["unmount", "force", path] : ["unmount", path]
        do {
            let outcome = try await Shell.run(binaries.diskutil, arguments, timeout: 60)
            if outcome.succeeded {
                Log.mount.info("Unmounted \(path, privacy: .public) (force: \(force))")
                return outcome.stdout
            }
            throw RcloneError.unexpectedMountState(
                "Could not unmount \(path): \(RcloneError.tail(of: outcome.stderr, lines: 2))"
            )
        } catch {
            // D2 escalation ladder: dead-server NFS mounts clear
            // inconsistently (the recorded probe verdict was P-A: plain
            // diskutil cleared it in ~8s; behavior varies run to run).
            // umount -f as the last resort covers the cases where
            // diskutil cannot. Only escalate on explicit force;
            // graceful failures surface as busy, not stale.
            guard force else { throw error }
            let normalized = Self.normalizeMountPath(path)
            Log.mount.info("diskutil force failed for \(path, privacy: .public); escalating to umount -f")
            // diskutil may still be mid-flight; give the ladder a moment.
            try? await Task.sleep(nanoseconds: 500_000_000)
            let outcome = try? await Shell.run(binaries.umount, ["-f", normalized], timeout: 15)
            if let outcome, outcome.succeeded {
                Log.mount.info("Unmounted \(normalized, privacy: .public) via umount -f escalation")
                return outcome.stdout
            }
            throw error
        }
    }

    /// The kernel mount table, tolerant form: [] when the probe
    /// cannot produce a trustworthy answer (legacy callers treat an
    /// empty table as "not mounted").
    func mountTable(timeout: TimeInterval = 10) async -> [MountEntry] {
        await mountTableChecked(timeout: timeout) ?? []
    }

    /// The kernel mount table, or nil when no trustworthy read
    /// succeeded (launch failure, timeout, or non-zero exit). Callers
    /// making destructive decisions must treat nil as "cannot
    /// verify", never as "nothing is mounted": conflating the two
    /// lets a transient probe failure green-light acting on a table
    /// that was never read. One retry absorbs the cold first spawn
    /// under load (observed as the exit-watcher cleaned flake class:
    /// a probe that outlives its budget read as an empty table and
    /// the stale-entry cleanup was skipped); the second attempt
    /// answers in milliseconds on any healthy host.
    func mountTableChecked(timeout: TimeInterval = 10) async -> [MountEntry]? {
        for _ in 0..<2 {
            if let outcome = try? await Shell.run(binaries.mount, [], timeout: timeout), outcome.succeeded {
                return Self.parseMountTable(outcome.stdout)
            }
        }
        return nil
    }

    func isMounted(path: String) async -> Bool {
        if await isMountedRaw(path) { return true }
        if await isMountedRaw(Self.normalizeMountPath(path)) { return true }
        return false
    }

    private func isMountedRaw(_ path: String) async -> Bool {
        await mountTable().contains { $0.mountPoint == path }
    }

    /// Resolves symlinks (/tmp -> /private/tmp) so mount table entries match.
    /// Uses realpath(3) on the path, falling back to resolving the parent
    /// directory (mount points may not exist yet). URL.resolvingSymlinksInPath
    /// does not reliably resolve intermediate symlinked components like /tmp.
    nonisolated static func normalizeMountPath(_ path: String) -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        if realpath(path, &buffer) != nil {
            return String(cString: buffer)
        }
        let nsPath = path as NSString
        let parent = nsPath.deletingLastPathComponent
        guard !parent.isEmpty, realpath(parent, &buffer) != nil else { return path }
        return String(cString: buffer) + "/" + nsPath.lastPathComponent
    }

    /// Parses `/sbin/mount` output into structured entries.
    /// Example line: `localhost:/tmp om3-src on /private/tmp/om3-mnt (nfs, nodev, nosuid, mounted by sulthonzh)`
    ///
    /// Parsing is anchored from the RIGHT for the option list (the
    /// trailing " (" starts it; mount options never contain parens).
    /// For the source/mount-point separator the anchor is " on /":
    /// kernel mount points are absolute paths, so the separator is
    /// the " on " that is immediately followed by a slash. Both sides
    /// can legitimately contain " on " - the mount point via drive
    /// names ("Skips on Ice") and the FUSE source via the user's
    /// remotePath ("gdrive:Work on Hold", which rclone puts in the
    /// source column for `rclone mount`) - and a bare first-or-last
    /// " on " anchor misparses one side or the other, hiding a live
    /// mount from every table consumer, including the orphan sweep's
    /// rescue check (which would then kill a live server). Only a
    /// path component ending in " on " could still confuse this
    /// anchor: drive names cannot produce one (the sanitizer strips
    /// slashes and trims trailing whitespace), but a remotePath
    /// cloud folder named "Work on " (trailing space) or a
    /// free-form custom mount path could. That residual class and
    /// its escalation triggers are accounted for in
    /// docs/adr-0002-mount-table-source.md.
    /// ADR 0002: whether a mount-table head contains more than one
    /// " on /" occurrence - the complete, exact signature of the
    /// parser's residual misparse class (a path component ending in
    /// " on ": reachable only through a remotePath or custom mount
    /// path, never a sanitized drive name). The parse keeps the
    /// first-match anchor; the caller logs the raw line so the
    /// fourth-defect tripwire can fire in the wild.
    nonisolated static func hasAmbiguousSeparator(_ head: String) -> Bool {
        guard let first = head.range(of: " on /") else { return false }
        return head.range(of: " on /", range: first.upperBound..<head.endIndex) != nil
    }

    nonisolated static func parseMountTable(_ output: String) -> [MountEntry] {
        var entries: [MountEntry] = []
        for rawLine in output.split(separator: "\n") {
            let line = String(rawLine)
            guard let parenRange = line.range(of: " (", options: .backwards) else { continue }
            let head = String(line[..<parenRange.lowerBound])
            guard let onRange = head.range(of: " on /") else { continue }
            // ADR 0002's ambiguity detector: keep the first-match
            // parse (identical behavior for every unambiguous line,
            // so v0.8.0's gate-reviewed evidence stays valid) and
            // surface the ambiguity - the fourth-defect tripwire
            // fires on exactly this signal.
            if Self.hasAmbiguousSeparator(head) {
                Log.mount.warning(
                    "ambiguous mount table line parsed on the first-match anchor: \(line, privacy: .public)")
            }
            let source = String(head[..<onRange.lowerBound])
            let mountPoint = String(head[head.index(before: onRange.upperBound)...])
            guard !source.isEmpty, !mountPoint.isEmpty else { continue }
            let parenContent = String(line[parenRange.upperBound...])
            let fileSystem = parenContent
                .trimmingCharacters(in: CharacterSet(charactersIn: ">()"))
                .split(separator: ",")
                .first.map(String.init) ?? ""
            entries.append(MountEntry(source: source, mountPoint: mountPoint, fileSystem: fileSystem))
        }
        return entries
    }

    /// Finds rclone processes belonging to a drive (used to adopt orphans
    /// after app relaunch). Matching requires the line to contain EVERY
    /// signature for the drive: the remote and the drive's unique log
    /// file token (the --log-file argv fragment). Two drives sharing
    /// one remote therefore match only their own process.
    func findRclonePids(drive: CloudDrive) async -> [Int32] {
        let signatures = Self.processSignatures(drive: drive)
        let configPath = configURL.path
        guard let outcome = try? await Shell.run(binaries.pgrep, ["-fl", "rclone"], timeout: 10) else {
            return []
        }
        var pids: [Int32] = []
        for rawLine in outcome.stdout.split(separator: "\n") {
            let line = String(rawLine)
            guard let separator = line.firstIndex(of: " "),
                  let pid = Int32(line[..<separator]) else { continue }
            if line.contains(configPath) && signatures.allSatisfy(line.contains) {
                pids.append(pid)
            }
        }
        return pids
    }

    /// True when the process has been reparented to launchd (ppid 1):
    /// its original parent is gone, the structural definition of an
    /// orphan left behind by an earlier session. Anything with a live
    /// parent (this app mid-mount, a sibling instance, a terminal-run
    /// rclone) is never the sweep's to touch. Fails closed: an
    /// unreadable answer counts as not-an-orphan. Same probe the
    /// orphaned-sign-in sweep uses.
    func isOrphan(pid: Int32) async -> Bool {
        guard let outcome = try? await Shell.run(binaries.ps, ["-o", "ppid=", "-p", String(pid)], timeout: 5),
              outcome.succeeded else {
            return false
        }
        let ppid = outcome.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return ppid == "1"
    }

    // MARK: Output line parsing (pure, unit tested)

    /// Validates and splits user-provided extra rclone arguments.
    /// Security-critical flags are rejected: the RC address, auth, and
    /// config path must never be overridden by user input.
    nonisolated static func validatedExtraArguments(_ raw: String) -> [String] {
        let parts = raw.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        // Flags that would break the app's security model if overridden.
        let denied = ["--rc-addr", "--rc-no-auth", "--rc-user", "--rc-pass",
                       "--rc-allow-origin", "--config", "--allow-other",
                       "--rc-addr=", "--rc-user=", "--rc-pass=", "--config="]
        let filtered = parts.filter { part in
            !denied.contains { part.hasPrefix($0) }
        }
        return filtered
    }

    nonisolated static func parseRCPort(line: String) -> Int? {
        guard let range = line.range(of: "remote control on http://127.0.0.1:") else { return nil }
        let digits = line[range.upperBound...].prefix(while: { $0.isNumber })
        return Int(digits)
    }

    /// `NOTICE: NFS Server running at 127.0.0.1:64175` -> 64175
    nonisolated static func parseNFSPort(line: String) -> Int? {
        guard line.contains("NFS Server running at") else { return nil }
        guard let colon = line.lastIndex(of: ":") else { return nil }
        let digits = line[line.index(after: colon)...].prefix(while: { $0.isNumber })
        return Int(digits)
    }

    /// Extracts the OAuth token blob from `rclone authorize` output:
    /// ```
    /// Paste the following into your remote machine --->
    /// {"access_token":...}
    /// <---End paste
    /// ```
    nonisolated static func parseAuthorizeToken(output: String) -> String? {
        guard let startMarker = output.range(of: "--->") else { return nil }
        let afterMarker = output[startMarker.upperBound...]
        guard let endMarker = afterMarker.range(of: "<---") else { return nil }
        let token = afterMarker[..<endMarker.lowerBound]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    /// Parses `rclone config userinfo` output. rclone prints either JSON
    /// (with `--json`) or sorted, right-aligned `key: value` lines
    /// (verified against rclone's own `fmt "%*s: %s"` printer). Keys are
    /// matched case-insensitively; the label is the email, else the name.
    /// Returns nil when neither yields a usable value.
    nonisolated static func parseUserInfo(output: String) -> AccountIdentity? {
        var email: String?
        var name: String?

        // JSON shape: slice from the first { to the last } and decode as a
        // flat string map (rclone serializes map[string]string).
        if let open = output.firstIndex(of: "{"), let close = output.lastIndex(of: "}"), open < close {
            let slice = output[open...close]
            if let data = String(slice).data(using: .utf8),
               let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: String] {
                for (key, value) in object {
                    assignUserInfoValue(value, lowercasedKey: key.lowercased(), email: &email, name: &name)
                }
            }
        }

        // Key: value lines (rclone's default printer, also a safe fallback
        // when the JSON decode failed).
        for line in output.split(separator: "\n") {
            guard let separator = line.firstIndex(of: ":") else { continue }
            let key = line[..<separator].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            assignUserInfoValue(value, lowercasedKey: key, email: &email, name: &name)
        }

        let identity = AccountIdentity(email: email, name: name)
        return identity.label.isEmpty ? nil : identity
    }

    nonisolated private static func assignUserInfoValue(_ value: String, lowercasedKey key: String, email: inout String?, name: inout String?) {
        guard !value.isEmpty else { return }
        switch key {
        case "email", "emailaddress", "useremail":
            if email == nil { email = value }
        case "name", "displayname", "fullname":
            if name == nil { name = value }
        default:
            break
        }
    }

    private func runRclone(_ arguments: [String], timeout: TimeInterval) async throws -> ExecOutcome {
        let binary = try requireBinary()
        return try await Shell.run(binary, arguments, timeout: timeout)
    }
}
