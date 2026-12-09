// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Foundation

enum OAuthError: LocalizedError {
    case tokenNotParsed(output: String)
    case cancelled
    case busy
    case redirectPortBusy(hint: String)

    var errorDescription: String? {
        switch self {
        case .tokenNotParsed(let output):
            let tail = OAuthError.redactedTail(of: output)
            return "Sign-in did not produce a token.\(tail.isEmpty ? "" : "\n" + tail)"
        case .cancelled:
            return "Sign-in was cancelled."
        case .busy:
            return "A sign-in is already in progress. Finish or cancel it first."
        case .redirectPortBusy(let hint):
            return """
            The sign-in redirect port 53682 is already in use\(hint.isEmpty ? "" : " (held by \(hint))"). \
            This usually means a stale sign-in process from an earlier session. \
            \(Brand.appName) clears its own orphans at launch; if this persists, close the other \
            sign-in or run: kill $(lsof -ti :53682)
            """
        }
    }

    /// Strips anything token-shaped from rclone output before it can reach
    /// an error surface (the token JSON must never be displayed).
    private static func redactedTail(of output: String, lines: Int = 6) -> String {
        let kept = output
            .split(separator: "\n", omittingEmptySubsequences: true)
            .filter { LogRedaction.isSafe(line: String($0)) }
        return kept.suffix(lines).joined(separator: "\n")
    }
}

/// Runs the browser OAuth handshake (`rclone authorize <type>`) and captures
/// the resulting token blob. The browser opens automatically; rclone prints
/// the token to stdout between ---> / <--- markers once the user finishes.
@MainActor
final class OAuthService: ObservableObject {
    enum Phase: Equatable {
        case idle
        case waitingForBrowser
        case captured
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle

    private var current: LiveProcess?
    /// System binary paths (injectable for tests; see SystemBinaries).
    let binaries: SystemBinaries

    init(binaries: SystemBinaries = .live) {
        self.binaries = binaries
    }
    /// Set by cancel() so a process exit WITHOUT a token can be
    /// classified as an intentional cancel (output-text matching is
    /// unreliable: a SIGTERM'd rclone often prints nothing at all).
    private var cancelRequested = false

    /// Blocking call: returns the raw token JSON (to be stored via
    /// `rclone config create <name> <type> token=<json>`). Only one
    /// browser flow may run at a time: the wizard and the drive
    /// repair flow share this service, and overlapping runs would
    /// cancel each other's process.
    func authorize(provider: ProviderKind, rclone: RcloneService) async throws -> String {
        let binary = try rclone.requireBinary()
        guard current == nil else { throw OAuthError.busy }
        cancelRequested = false
        // rclone's built-in OAuth client uses a FIXED redirect port
        // (127.0.0.1:53682); an orphaned authorize from a previous app
        // session holds it and every new sign-in dies with
        // "address already in use". Clear our own orphans first.
        await clearOrphanedSignIns(binaryPath: binary.path)
        phase = .waitingForBrowser
        defer { if phase == .waitingForBrowser { phase = .idle } }

        // No timeout: the user takes as long as the browser flow takes.
        // `rclone authorize <type>` opens the default browser itself.
        let process = try LiveProcess(program: binary, arguments: ["authorize", provider.rcloneType]) { _ in }
        current = process
        defer { current = nil }

        _ = await process.exitStatus()
        let output = process.stdoutString() + "\n" + process.stderrString()

        // rclone's fatal "bind: address already in use" for the fixed
        // redirect port deserves its own actionable message.
        if Self.outputIndicatesPortConflict(output) {
            phase = .failed("Sign-in port busy.")
            throw OAuthError.redirectPortBusy(hint: "")
        }

        guard let token = RcloneService.parseAuthorizeToken(output: output) else {
            if processWasCancelled(output) || cancelRequested {
                phase = .failed("Sign-in cancelled.")
                throw OAuthError.cancelled
            }
            let message = "Sign-in finished without a token."
            phase = .failed(message)
            throw OAuthError.tokenNotParsed(output: output)
        }
        phase = .captured
        return token
    }

    func cancel() {
        cancelRequested = true
        current?.terminate()
    }

    // MARK: Stale sign-in cleanup

    /// Detects the fixed redirect port being taken (rclone's built-in
    /// OAuth client always binds 127.0.0.1:53682).
    nonisolated static func outputIndicatesPortConflict(_ output: String) -> Bool {
        output.contains("address already in use")
    }

    /// Parses `pgrep -fl rclone authorize` output into pids + command
    /// lines (pure, unit tested).
    nonisolated static func parseAuthorizeProcessLines(_ output: String) -> [(pid: Int32, command: String)] {
        var pairs: [(Int32, String)] = []
        for rawLine in output.split(separator: "\n") {
            let line = String(rawLine)
            guard let separator = line.firstIndex(of: " "),
                  let pid = Int32(line[..<separator]) else { continue }
            pairs.append((pid, String(line[line.index(after: separator)...])))
        }
        return pairs
    }

    /// Terminates orphaned `rclone authorize` processes spawned by an
    /// earlier app session that died mid-sign-in (parent PID 1). They
    /// hold the fixed redirect port forever and block every future
    /// sign-in. Live-parented processes are never touched: they belong
    /// to a running app or the user's own terminal.
    func clearOrphanedSignIns(binaryPath: String) async {
        guard let outcome = try? await Shell.run(binaries.pgrep, ["-fl", "rclone authorize"], timeout: 10) else {
            return
        }
        for (pid, command) in Self.parseAuthorizeProcessLines(outcome.stdout) {
            guard command.contains(binaryPath), command.contains(" authorize ") || command.hasSuffix(" authorize") else { continue }
            // Orphan check: parent PID 1 means the spawning app is gone.
            guard let parentOutcome = try? await Shell.run(binaries.ps, ["-o", "ppid=", "-p", String(pid)], timeout: 5) else { continue }
            let ppid = parentOutcome.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard ppid == "1" else { continue }
            Log.app.info("Clearing orphaned sign-in process \(pid)")
            Shell.signal(pid: pid, SIGTERM)
        }
    }

    private func processWasCancelled(_ output: String) -> Bool {
        output.contains("signal: killed")
            || output.contains("interrupt")
            || output.lowercased().contains("context canceled")
    }
}

// MARK: - Account identity resolution

/// The default OneDrive drive for a signed-in account. rclone's onedrive
/// backend REQUIRES drive_id and drive_type at mount time (NewFs
/// hard-errors without them), so discovering this is a mandatory step of
/// the OneDrive sign-in flow - not a best-effort label.
struct OneDriveDrive: Equatable {
    let id: String
    /// personal | business | documentLibrary (rclone config values).
    let driveType: String
}

/// Resolves the signed-in account's display label, best effort:
///
/// 1. rclone's own `config userinfo` on the freshly created remote
///    (works for backends that implement the feature: jottacloud,
///    seafile, ...).
/// 2. The provider's own API with the just-minted access token:
///    Google Drive `about` (emailAddress), Dropbox
///    `users/get_current_account`, OneDrive offline decode of the
///    access token JWT (preferred_username). All URLs are compile-time
///    constants on the provider's own domain.
/// 3. Nothing - the wizard degrades to an editable label.
///
/// The access token rides in the Authorization header only: never argv,
/// never logs, never persisted anywhere new (rclone.conf keeps being the
/// single store). Failures are silent by design; the email itself is
/// never logged.
enum AccountIdentityResolver {
    private static let googleAboutURL = URL(string: "https://www.googleapis.com/drive/v3/about?fields=user(emailAddress)")!
    private static let dropboxAccountURL = URL(string: "https://api.dropboxapi.com/2/users/get_current_account")!
    private static let oneDriveDriveURL = URL(string: "https://graph.microsoft.com/v1.0/me/drive")!
    private static let requestTimeout: TimeInterval = 8

    /// Ephemeral session: no on-disk cache, no persistent storage - the
    /// bearer token (request header) and the response (the email) must
    /// never be written anywhere; rclone.conf stays their only home.
    /// Internal (not private) so callers can default to it while tests
    /// inject a stubbed session.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = requestTimeout
        return URLSession(configuration: configuration)
    }()

    /// Full resolution chain for the wizard's account step.
    static func resolve(
        provider: ProviderKind,
        remoteName: String?,
        tokenJSON: String?,
        rclone: RcloneService,
        session: URLSession = AccountIdentityResolver.session
    ) async -> String? {
        if let remoteName, let identity = await rclone.configUserInfo(remote: remoteName + ":") {
            return identity.label
        }
        switch provider {
        case .s3, .sftp:
            return nil
        case .googleDrive:
            guard let accessToken = parseAccessToken(from: tokenJSON ?? "") else { return nil }
            return await googleEmail(accessToken: accessToken, session: session)
        case .dropbox:
            guard let accessToken = parseAccessToken(from: tokenJSON ?? "") else { return nil }
            return await dropboxEmail(accessToken: accessToken, session: session)
        case .oneDrive:
            guard let accessToken = parseAccessToken(from: tokenJSON ?? "") else { return nil }
            return microsoftEmail(fromAccessToken: accessToken)
        }
    }

    // MARK: Token parsing (pure)

    /// Extracts the access token from the `rclone authorize` token blob.
    static func parseAccessToken(from tokenJSON: String) -> String? {
        guard let data = tokenJSON.data(using: .utf8),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let token = object["access_token"] as? String,
              !token.isEmpty else {
            return nil
        }
        return token
    }

    /// `{"user":{"emailAddress":"..."}}` from the Drive v3 about endpoint.
    static func googleEmail(from data: Data) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let user = object["user"] as? [String: Any],
              let email = user["emailAddress"] as? String,
              !email.isEmpty else {
            return nil
        }
        return email
    }

    /// `{"email":"..."}` from Dropbox users/get_current_account.
    static func dropboxEmail(from data: Data) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let email = object["email"] as? String,
              !email.isEmpty else {
            return nil
        }
        return email
    }

    /// Offline decode of a Microsoft Entra access token JWT (three
    /// dot-separated base64url segments). Identity claims only - no
    /// signature verification, this is display metadata, not auth.
    static func microsoftEmail(fromAccessToken token: String) -> String? {
        let segments = token.split(separator: ".")
        guard segments.count == 3, !segments[1].isEmpty else { return nil }
        var base64 = segments[1]
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let data = Data(base64Encoded: base64),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        for claim in ["preferred_username", "email", "upn"] {
            if let value = object[claim] as? String, !value.isEmpty {
                return value
            }
        }
        return nil
    }

    // MARK: OneDrive drive discovery (required for the remote to work)

    /// Looks up the account's default drive so the remote can store
    /// drive_id + drive_type (without them rclone's onedrive backend
    /// refuses to mount). Returns nil on any failure; the caller treats
    /// that as a hard sign-in error with a retry. Session injectable for
    /// tests (default: the token-private ephemeral session).
    static func oneDriveDefaultDrive(accessToken: String, session: URLSession = AccountIdentityResolver.session) async -> OneDriveDrive? {
        var request = URLRequest(url: oneDriveDriveURL)
        request.timeoutInterval = requestTimeout
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            return nil
        }
        return parseOneDriveDrive(from: data)
    }

    /// `{"id":"b!...","driveType":"personal","name":"OneDrive",...}` from
    /// GET /v1.0/me/drive. Both id and driveType are required - rclone
    /// errors on either being empty.
    static func parseOneDriveDrive(from data: Data) -> OneDriveDrive? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let id = object["id"] as? String, !id.isEmpty,
              let driveType = object["driveType"] as? String, !driveType.isEmpty else {
            return nil
        }
        return OneDriveDrive(id: id, driveType: driveType)
    }

    // MARK: Provider lookups (thin; failures are silent)

    static func googleEmail(accessToken: String, session: URLSession = AccountIdentityResolver.session) async -> String? {
        var request = URLRequest(url: googleAboutURL)
        request.timeoutInterval = requestTimeout
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            return nil
        }
        return googleEmail(from: data)
    }

    static func dropboxEmail(accessToken: String, session: URLSession = AccountIdentityResolver.session) async -> String? {
        var request = URLRequest(url: dropboxAccountURL)
        request.timeoutInterval = requestTimeout
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            return nil
        }
        return dropboxEmail(from: data)
    }
}
