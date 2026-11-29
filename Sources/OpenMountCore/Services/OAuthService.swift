import Foundation

enum OAuthError: LocalizedError {
    case tokenNotParsed(output: String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .tokenNotParsed(let output):
            let tail = OAuthError.redactedTail(of: output)
            return "Sign-in did not produce a token.\(tail.isEmpty ? "" : "\n" + tail)"
        case .cancelled:
            return "Sign-in was cancelled."
        }
    }

    /// Strips anything token-shaped from rclone output before it can reach
    /// an error surface (the token JSON must never be displayed).
    private static func redactedTail(of output: String, lines: Int = 6) -> String {
        let kept = output
            .split(separator: "\n", omittingEmptySubsequences: true)
            .filter { line in
                let lower = line.lowercased()
                return !lower.contains("access_token")
                    && !lower.contains("refresh_token")
                    && !line.hasPrefix("{")
                    && !line.hasPrefix("--->")
            }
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

    /// Blocking call: returns the raw token JSON (to be stored via
    /// `rclone config create <name> <type> token=<json>`).
    func authorize(provider: ProviderKind, rclone: RcloneService) async throws -> String {
        let binary = try rclone.requireBinary()
        phase = .waitingForBrowser
        defer { if phase == .waitingForBrowser { phase = .idle } }

        // No timeout: the user takes as long as the browser flow takes.
        // `rclone authorize <type>` opens the default browser itself.
        let process = try LiveProcess(program: binary, arguments: ["authorize", provider.rcloneType]) { _ in }
        current = process
        defer { current = nil }

        _ = await process.exitStatus()
        let output = process.stdoutString() + "\n" + process.stderrString()

        guard let token = RcloneService.parseAuthorizeToken(output: output) else {
            if processWasCancelled(output) {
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
        current?.terminate()
    }

    private func processWasCancelled(_ output: String) -> Bool {
        output.contains("signal: killed")
            || output.contains("interrupt")
            || output.lowercased().contains("context canceled")
    }
}
