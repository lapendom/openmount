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

    /// POSTs `{}` and decodes the JSON response into D.
    func post<D: Decodable>(_ endpoint: String, as type: D.Type, timeout: TimeInterval = 4) async throws -> D {
        var request = URLRequest(url: baseURL.appendingPathComponent(endpoint))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let raw = "\(credentials.user):\(credentials.password)".data(using: .utf8) ?? Data()
        request.setValue("Basic \(raw.base64EncodedString())", forHTTPHeaderField: "Authorization")
        request.httpBody = Data("{}".utf8)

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

    /// Recursively refreshes the directory cache (used after sleep/wake).
    func refresh() async {
        struct EmptyReply: Decodable {}
        _ = try? await post("vfs/refresh", as: EmptyReply.self, timeout: 30)
    }

    /// Emergency graceful stop. Only call after an unmount attempt.
    func quit() async {
        struct EmptyReply: Decodable {}
        _ = try? await post("core/quit", as: EmptyReply.self, timeout: 10)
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

    // MARK: Mount command construction (pure, unit tested)

    /// Builds the exact rclone argument vector for a mount.
    ///
    /// NFS: `rclone --config <conf> nfsmount <remote> <path> ...`
    /// FUSE: `rclone --config <conf> mount <remote> <path> ...`
    ///
    /// Both run in the FOREGROUND (no --daemon): OpenMount owns the process
    /// lifecycle. Each mount gets its own RC server on a random loopback
    /// port with random basic-auth credentials.
    nonisolated static func mountArguments(
        drive: CloudDrive,
        backend: ResolvedBackend,
        configPath: String,
        rc: RCCredentials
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

        args += ["--transfers", "4", "--checkers", "8"]
        args += ["--rc", "--rc-addr", "127.0.0.1:0", "--rc-user", rc.user, "--rc-pass", rc.password]
        args += ["--log-level", "INFO"]

        let extra = drive.extraArguments.split(whereSeparator: { $0 == " " || $0 == "\t" })
        if !extra.isEmpty {
            args += extra.map(String.init)
        }
        return args
    }

    // MARK: Mount lifecycle primitives

    /// Spawns the foreground rclone mount process. Every log line (stdout
    /// and stderr merged) streams into `onLine` on a background queue.
    func startMountProcess(
        drive: CloudDrive,
        backend: ResolvedBackend,
        rc: RCCredentials,
        onLine: @escaping @Sendable (String) -> Void
    ) throws -> LiveProcess {
        let binary = try requireBinary()
        let args = Self.mountArguments(drive: drive, backend: backend, configPath: configURL.path, rc: rc)
        Log.mount.info("Spawning rclone \(backend.rawValue) mount for \(drive.name, privacy: .public)")
        return try LiveProcess(program: binary, arguments: args, onLine: onLine)
    }

    /// Waits until the mount appears in the macOS mount table. Fails fast
    /// (with the rclone stderr tail) when the process dies first.
    func waitForMount(path: String, process: LiveProcess, timeout: TimeInterval) async throws {
        let normalized = Self.normalizeMountPath(path)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !process.isRunning {
                throw RcloneError.mountProcessDied(output: process.stderrString())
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

    /// Finds rclone processes belonging to a mount (used to adopt orphans
    /// after app relaunch). Matches our config path AND the mount point.
    func findRclonePids(configPath: String, mountPath: String) async -> [Int32] {
        guard let outcome = try? await Shell.run("/usr/bin/pgrep", ["-fl", "rclone"], timeout: 10) else {
            return []
        }
        var pids: [Int32] = []
        for rawLine in outcome.stdout.split(separator: "\n") {
            let line = String(rawLine)
            guard let separator = line.firstIndex(of: " "),
                  let pid = Int32(line[..<separator]) else { continue }
            if line.contains(configPath) && line.contains(mountPath) {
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

    private func runRclone(_ arguments: [String], timeout: TimeInterval) async throws -> ExecOutcome {
        let binary = try requireBinary()
        return try await Shell.run(binary, arguments, timeout: timeout)
    }
}
