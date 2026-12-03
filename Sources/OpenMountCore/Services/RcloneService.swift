import Foundation
import Darwin

// MARK: - Remote-control credentials

/// Random per-mount credentials for the rclone RC loopback server, so no
/// other local process can drive our mount's API.
struct RCCredentials: Codable, Equatable {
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
            return "Connection test failed: \(RcloneError.tail(of: output))"
        case .mountProcessDied(let output):
            let tail = RcloneError.tail(of: output)
            return "rclone exited before the mount completed.\(tail.isEmpty ? "" : "\n" + tail)"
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
struct RcloneRCClient {
    let port: Int
    let credentials: RCCredentials

    init?(port: Int?, credentials: RCCredentials) {
        guard let port else { return nil }
        self.port = port
        self.credentials = credentials
    }

    var baseURL: URL {
        URL(string: "http://127.0.0.1:\(port)")!
    }

    /// Posts JSON parameters and decodes the JSON response into D.
    func post<D: Decodable>(
        _ endpoint: String,
        parameters: [String: String] = [:],
        as type: D.Type,
        timeout: TimeInterval = 4
    ) async throws -> D {
        var request = URLRequest(url: baseURL.appendingPathComponent(endpoint))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let raw = "\(credentials.user):\(credentials.password)".data(using: .utf8) ?? Data()
        request.setValue("Basic \(raw.base64EncodedString())", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(parameters)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw RcloneError.rcTransport("Invalid response from rclone rc")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw RcloneError.rcTransport("rclone rc returned HTTP \(http.statusCode) for \(endpoint)")
        }
        do {
            return try JSONDecoder().decode(D.self, from: data)
        } catch {
            throw RcloneError.rcTransport("Unreadable response from rclone rc for \(endpoint)")
        }
    }

    func stats() async -> VFSStats? {
        try? await post("vfs/stats", as: VFSStats.self)
    }

    func uploadQueue() async throws -> [VFSQueueEntry] {
        let reply = try await post("vfs/queue", as: VFSQueueReply.self)
        return reply.queue ?? []
    }

    /// Best-effort root directory refresh after sleep/wake.
    func refresh() async {
        try? await refreshDirectory("")
    }

    /// Re-reads a single directory without touching the write-back cache.
    func refreshDirectory(_ path: String) async throws {
        let response = try await post(
            "vfs/refresh",
            parameters: path.isEmpty ? [:] : ["dir": path],
            as: VFSRefreshReply.self,
            timeout: 30
        )
        try response.checkDirectory(path)
    }

    /// Emergency graceful stop. Only call after an unmount attempt.
    func quit() async {
        struct EmptyReply: Decodable {}
        _ = try? await post("core/quit", as: EmptyReply.self, timeout: 10)
    }
}

/// The RC endpoint can return directory-specific errors with HTTP 200.
struct VFSRefreshReply: Decodable {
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
        let erroredFiles: Int?
        let outOfSpace: Bool?

        var uploadStatus: UploadStatus? {
            guard let queued = uploadsQueued, let active = uploadsInProgress else { return nil }
            return UploadStatus(queued: queued, active: active, errors: erroredFiles ?? 0, outOfSpace: outOfSpace ?? false)
        }
    }

    let diskCache: DiskCache?
    let inUse: Int?
}

struct VFSQueueEntry: Decodable, Identifiable {
    let id: Int64
    let name: String
    let size: Int64
    let tries: Int
    let uploading: Bool
}

private struct VFSQueueReply: Decodable {
    let queue: [VFSQueueEntry]?
}

struct BatchFile: Decodable, Equatable {
    let path: String
    let size: Int64

    private enum CodingKeys: String, CodingKey {
        case path = "Path"
        case size = "Size"
    }
}

struct BatchAudit {
    let localCount: Int
    let matchingCount: Int
    let missing: [BatchFile]
    let mismatched: [BatchFile]

    init(local: [BatchFile], remote: [BatchFile]) {
        let byPath = Dictionary(grouping: remote, by: \.path)
        localCount = local.count
        missing = local.filter { byPath[$0.path] == nil }.sorted { $0.path < $1.path }
        mismatched = local.filter { file in
            guard let matches = byPath[file.path] else { return false }
            return matches.count != 1 || file.size < 0 || matches[0].size != file.size
        }.sorted { $0.path < $1.path }
        matchingCount = local.count - missing.count - mismatched.count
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

    init(configURL: URL? = nil) {
        self.configURL = configURL ?? ConfigStore.defaultDirectory().appendingPathComponent("rclone.conf")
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

    /// Creates a remote section. `parameters` are raw key/value pairs; rclone
    /// auto-obscures password-typed fields (`--obscure` forces it).
    func configCreate(name: String, type: String, parameters: [String: String], obscure: Bool = false) async throws {
        var args = ["--config", configURL.path, "config", "create", name, type, "--non-interactive"]
        if obscure { args.append("--obscure") }
        for (key, value) in parameters.sorted(by: { $0.key < $1.key }) {
            args += [key, value]
        }
        let outcome = try await runRclone(args, timeout: 60)
        guard outcome.succeeded else {
            throw RcloneError.configWriteFailed(remote: name, output: outcome.stderr)
        }
    }

    func configDelete(name: String) async throws {
        let outcome = try await runRclone(["--config", configURL.path, "config", "delete", name], timeout: 30)
        guard outcome.succeeded else {
            throw RcloneError.configWriteFailed(remote: name, output: outcome.stderr)
        }
    }

    /// Updates keys on an existing remote section non-interactively.
    /// Passing a token stores exactly that token (verified rclone
    /// semantics), which is how re-authorization refreshes a remote.
    func configUpdate(name: String, parameters: [String: String]) async throws {
        let outcome = try await runRclone(
            Self.configUpdateArguments(name: name, parameters: parameters, configPath: configURL.path),
            timeout: 60
        )
        guard outcome.succeeded else {
            throw RcloneError.configWriteFailed(remote: name, output: outcome.stderr)
        }
    }

    /// `rclone --config <conf> config update <name> --non-interactive
    /// key value ...` (sorted for determinism, like configCreate).
    nonisolated static func configUpdateArguments(name: String, parameters: [String: String], configPath: String) -> [String] {
        var args = ["--config", configPath, "config", "update", name, "--non-interactive"]
        for (key, value) in parameters.sorted(by: { $0.key < $1.key }) {
            args += [key, value]
        }
        return args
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

    /// Obscures a password exactly the way rclone itself does, so it can be
    /// stored safely in rclone.conf.
    func obscure(_ secret: String) async throws -> String {
        let outcome = try await runRclone(["--config", configURL.path, "obscure", secret], timeout: 15)
        guard outcome.succeeded else {
            throw RcloneError.configWriteFailed(remote: "(obscure)", output: outcome.stderr)
        }
        return outcome.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Proves a remote works before saving it (also triggers a token refresh
    /// for OAuth remotes, which rclone writes back to the config file).
    func testConnection(remote: String) async throws {
        let outcome = try await runRclone(["--config", configURL.path, "lsd", remote, "--max-depth", "1"], timeout: 25)
        guard outcome.succeeded else {
            throw RcloneError.connectionFailed(remote: remote, output: outcome.stderr)
        }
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
        args.append(backend == .fuse ? "mount" : "nfsmount")
        args += [drive.mountedRemote, drive.mountPath]
        args += ["--volname", drive.name]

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
        if let ahead = vfs.readAheadMB {
            args += ["--vfs-read-ahead", "\(ahead)M"]
        }
        args += ["--vfs-write-back", "\(vfs.writeBackSeconds)s"]
        if vfs.ignoreAppleXattr {
            args.append("--noapplexattr")
        }

        // Per-drive cache directory: mounts of the same remote section
        // would otherwise share rclone's VFS cache.
        args += ["--cache-dir", cacheDir]

        args += ["--transfers", "4", "--checkers", "8"]
        args += ["--rc", "--rc-addr", "127.0.0.1:0"]
        args += ["--log-file", logFile]
        args += ["--log-level", "INFO"]

        let extra = drive.extraArguments.split(whereSeparator: { $0 == " " || $0 == "\t" })
        if !extra.isEmpty {
            args += extra.map(String.init)
        }
        return args
    }

    /// Substring unique to this drive's rclone argv: the remote, the mount
    /// point, and the volname flag that always follows it. Used to adopt
    /// orphaned processes after app relaunch without false positives on
    /// drive names that are prefixes of each other ("Drive" vs "Drive 2").
    nonisolated static func processSignature(drive: CloudDrive) -> String {
        "\(drive.mountedRemote) \(drive.mountPath) --volname"
    }

    // MARK: Mount lifecycle primitives

    /// A started mount: the process (null stdio, log-file based) plus the
    /// tail reader streaming its log lines.
    struct MountSpawn {
        let process: LiveProcess
        let logTail: LogFileTail
        let logFile: URL
    }

    /// Spawns the foreground rclone mount process and starts tailing its
    /// log file. Log lines (including the RC port notice) stream into
    /// `onLine` on a background queue.
    ///
    /// The process gets null stdio on purpose: mounts must survive the
    /// app's death, and a broken-pipe log write would kill rclone
    /// (verified). RC credentials ride in the environment, not argv.
    /// The tail is opened BEFORE the spawn: a failed spawn then only stops
    /// an empty tail, never orphans a running rclone.
    func startMount(
        drive: CloudDrive,
        backend: ResolvedBackend,
        rc: RCCredentials,
        logFile: URL,
        onLine: @escaping @Sendable (String) -> Void
    ) throws -> MountSpawn {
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
            return MountSpawn(process: process, logTail: logTail, logFile: logFile)
        } catch {
            logTail.stop()
            throw error
        }
    }

    /// Waits until the mount appears in the macOS mount table. Fails fast
    /// when the process dies first (details land in the caller's log ring
    /// buffer via the tailed log file).
    func waitForMount(
        path: String,
        process: LiveProcess,
        timeout: TimeInterval,
        onPoll: () -> Void = {}
    ) async throws {
        let normalized = Self.normalizeMountPath(path)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            onPoll()
            if !process.isRunning {
                throw RcloneError.mountProcessDied(output: "")
            }
            if await isMountedRaw(path) { return }
            if await isMountedRaw(normalized) { return }
            try await Task.sleep(nanoseconds: 400_000_000)
        }
        throw RcloneError.mountTimeout(path: path)
    }

    // MARK: Unmount + mount table

    /// `diskutil unmount [force]`. The SAFE order (verified): unmount the
    /// volume first; rclone exits by itself once the mount is gone. Killing
    /// rclone while still mounted leaves a stale NFS mount.
    @discardableResult
    func unmountVolume(at path: String, force: Bool) async throws -> String {
        let arguments = force ? ["unmount", "force", path] : ["unmount", path]
        let outcome = try await Shell.run("/usr/sbin/diskutil", arguments, timeout: 60)
        if outcome.succeeded {
            Log.mount.info("Unmounted \(path, privacy: .public) (force: \(force))")
            return outcome.stdout
        }
        throw RcloneError.unexpectedMountState(
            "Could not unmount \(path): \(RcloneError.tail(of: outcome.stderr, lines: 2))"
        )
    }

    func mountTable() async -> [MountEntry] {
        guard let outcome = try? await Shell.run("/sbin/mount", [], timeout: 10) else { return [] }
        return Self.parseMountTable(outcome.stdout)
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
    /// Parsing is anchored from the RIGHT: the trailing " (" starts the
    /// option list, and the LAST " on " in the head separates source from
    /// mount point. Both source (NFS export path) and mount point (volume
    /// name) may contain spaces; the mount options never contain parens.
    nonisolated static func parseMountTable(_ output: String) -> [MountEntry] {
        var entries: [MountEntry] = []
        for rawLine in output.split(separator: "\n") {
            let line = String(rawLine)
            guard let parenRange = line.range(of: " (", options: .backwards) else { continue }
            let head = String(line[..<parenRange.lowerBound])
            guard let onRange = head.range(of: " on ", options: .backwards) else { continue }
            let source = String(head[..<onRange.lowerBound])
            let mountPoint = String(head[onRange.upperBound...])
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
    /// after app relaunch). Matching is anchored on the drive's argv
    /// signature (remote + mount point + the --volname flag that follows)
    /// plus our config path, so prefix-named drives ("Drive" vs
    /// "Drive 2") never cross-match.
    func findRclonePids(drive: CloudDrive) async -> [Int32] {
        let signature = Self.processSignature(drive: drive)
        let configPath = configURL.path
        guard let outcome = try? await Shell.run("/usr/bin/pgrep", ["-fl", "rclone"], timeout: 10) else {
            return []
        }
        var pids: [Int32] = []
        for rawLine in outcome.stdout.split(separator: "\n") {
            let line = String(rawLine)
            guard let separator = line.firstIndex(of: " "),
                  let pid = Int32(line[..<separator]) else { continue }
            if line.contains(configPath) && line.contains(signature) {
                pids.append(pid)
            }
        }
        return pids
    }

    // MARK: Output line parsing (pure, unit tested)

    /// `NOTICE : Serving remote control on http://127.0.0.1:64702/` -> 64702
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

    func auditBatch(local: URL, remote: String) async throws -> BatchAudit {
        async let localFiles = listBatchFiles(at: local.path)
        async let remoteFiles = listBatchFiles(at: remote)
        return try await BatchAudit(local: localFiles, remote: remoteFiles)
    }

    func uploadMissing(_ files: [BatchFile], from local: URL, to remote: String) async throws {
        guard !files.isEmpty else { return }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("openmount-copy-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: work) }

        let names = files.map(\.path)
        guard names.allSatisfy({ path in
            path.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }
        }) else {
            throw RcloneError.unexpectedMountState("The comparison contains an invalid relative file path.")
        }
        let lineSafe = names.filter { !$0.contains("\n") && !$0.contains("\r") }
        if !lineSafe.isEmpty {
            let manifest = work.appendingPathComponent("files.txt")
            try (lineSafe.joined(separator: "\n") + "\n").write(to: manifest, atomically: true, encoding: .utf8)
            try await runBatchCommand([
                "copy", "--ignore-existing", "--files-from-raw", manifest.path, local.path, remote
            ], timeout: 3600)
        }
        for name in names where name.contains("\n") || name.contains("\r") {
            try Task.checkCancellation()
            let destination = remote + (remote.hasSuffix(":") ? "" : "/") + name
            try await runBatchCommand([
                "copyto", "--ignore-existing", local.appendingPathComponent(name).path, destination
            ], timeout: 3600)
        }
    }

    private func listBatchFiles(at path: String) async throws -> [BatchFile] {
        let outcome = try await runBatchCommand([
            "lsjson", "--recursive", "--files-only", "--no-mimetype", "--no-modtime", path
        ], timeout: 600)
        return try JSONDecoder().decode([BatchFile].self, from: Data(outcome.stdout.utf8))
    }

    @discardableResult
    private func runBatchCommand(_ arguments: [String], timeout: TimeInterval) async throws -> ExecOutcome {
        let outcome = try await runRclone(["--config", configURL.path] + arguments, timeout: timeout)
        guard outcome.succeeded else {
            throw RcloneError.unexpectedMountState(RcloneError.tail(of: outcome.stderr))
        }
        return outcome
    }

    private func runRclone(_ arguments: [String], timeout: TimeInterval) async throws -> ExecOutcome {
        let binary = try requireBinary()
        return try await Shell.run(binary, arguments, timeout: timeout)
    }
}
