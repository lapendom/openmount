// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Foundation
import CryptoKit

enum DependencyError: LocalizedError {
    case brewNotFound
    case downloadFailed(String)
    case checksumMismatch(expected: String, actual: String)
    case installFailed(String)
    case noPkgAsset
    case notManagedBinary

    var errorDescription: String? {
        switch self {
        case .brewNotFound:
            return "Homebrew was not found. Use the direct download instead."
        case .downloadFailed(let reason):
            return "Download failed: \(reason)"
        case .checksumMismatch:
            return "Checksum mismatch - the downloaded file is corrupt or was modified. Aborting install."
        case .installFailed(let output):
            return "Install failed: \(output)"
        case .noPkgAsset:
            return "No installer package found in the latest FUSE-T release."
        case .notManagedBinary:
            return "Updates are only supported for the rclone binary managed by \(Brand.appName) (in Application Support)."
        }
    }
}

/// Detects and installs the pieces OpenMount needs:
///
/// - `rclone` (required): searched in OpenMount's Application Support bin,
///   Homebrew locations, and PATH. Installable via Homebrew or direct
///   download (checksum-verified) into
///   ~/Library/Application Support/OpenMount/bin.
/// - FUSE-T (optional): kext-less FUSE. Installed from the official GitHub
///   release pkg (one admin password dialog).
/// - macFUSE (optional, detect-only): kext-based FUSE the user may already
///   have; installing it requires lowering SIP, which OpenMount will never
///   do on the user's behalf.
@MainActor
final class DependencyManager: ObservableObject {
    enum State: Equatable {
        case missing
        case checking
        case ok(path: String, version: String)
        case installing(step: String)
        case failed(String)

        var isOK: Bool {
            if case .ok = self { return true }
            return false
        }
    }

    @Published private(set) var rcloneState: State = .checking
    @Published private(set) var fuseTState: State = .missing
    @Published private(set) var macFuseState: State = .missing

    /// ~/Library/Application Support/OpenMount/bin
    let managedBinDirectory: URL

    /// System binary paths (injectable for tests; see SystemBinaries).
    private let binaries: SystemBinaries

    /// HTTP session for downloads and API calls (injectable so tests can
    /// stub transport with a URLProtocol session).
    private let session: URLSession

    /// Homebrew PATH used when we invoke brew (GUI apps see a minimal PATH).
    static let homebrewPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

    /// Documented terminal command for users who prefer installing FUSE-T
    /// via Homebrew themselves.
    static let brewTapCommand = "brew install macos-fuse-t/homebrew-cask/fuse-t"

    init(directory: URL? = nil, binaries: SystemBinaries = .live, session: URLSession = .shared) {
        let base = directory ?? ConfigStore.defaultDirectory()
        managedBinDirectory = base.appendingPathComponent("bin", isDirectory: true)
        self.binaries = binaries
        self.session = session
    }

    var rcloneURL: URL? {
        if case .ok(let path, _) = rcloneState {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    var anyFuseAvailable: Bool {
        fuseTState.isOK || macFuseState.isOK
    }

    // MARK: - Detection

    func refresh(preferredRclonePath: String? = nil) async {
        rcloneState = .checking
        if let url = await Self.locateRclone(
            managedBin: managedBinDirectory,
            preferred: preferredRclonePath,
            wellKnownPaths: binaries.rcloneSearchPaths,
            environmentPath: binaries.environmentPath
        ) {
            let version = await RcloneService.probeVersion(at: url) ?? "?"
            rcloneState = .ok(path: url.path, version: version)
            Log.deps.info("rclone found at \(url.path, privacy: .public) version \(version, privacy: .public)")
        } else {
            rcloneState = .missing
            Log.deps.info("rclone not found")
        }

        fuseTState = Self.fuseTPresent(paths: binaries.fuseTSearchPaths)
            ? .ok(path: "/usr/local/lib (FUSE-T)", version: "")
            : .missing
        macFuseState = Self.macFUSEPresent(paths: binaries.macFUSEPaths)
            ? .ok(path: "/Library/Filesystems/macfuse.fs", version: "")
            : .missing
    }

    /// GUI apps get a minimal PATH, so every well-known location is probed
    /// explicitly before PATH is consulted.
    static func locateRclone(
        managedBin: URL,
        preferred: String? = nil,
        wellKnownPaths: [String]? = nil,
        environmentPath: String? = nil
    ) async -> URL? {
        var candidates: [URL] = []
        if let preferred, !preferred.isEmpty {
            candidates.append(URL(fileURLWithPath: (preferred as NSString).expandingTildeInPath))
        }
        candidates.append(managedBin.appendingPathComponent("rclone"))
        // This default mirrors SystemBinaries.live.rcloneSearchPaths; the
        // value is kept inline so direct call sites (tests) stay simple.
        for path in wellKnownPaths ?? ["/opt/homebrew/bin/rclone", "/usr/local/bin/rclone"] {
            candidates.append(URL(fileURLWithPath: path))
        }
        for dir in (environmentPath ?? ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":") {
            candidates.append(URL(fileURLWithPath: String(dir)).appendingPathComponent("rclone"))
        }
        for url in candidates where FileManager.default.isExecutableFile(atPath: url.path) {
            return url
        }
        return nil
    }

    static func fuseTPresent(paths: [String] = [
        "/usr/local/lib/libfuse-t.dylib",
        "/usr/local/lib/libfuse-t.2.dylib",
        "/usr/local/bin/fuse-t",
    ]) -> Bool {
        paths.contains { FileManager.default.fileExists(atPath: $0) }
    }

    static func macFUSEPresent(paths: [String] = [
        "/Library/Filesystems/macfuse.fs",
        "/usr/local/lib/libfuse.2.dylib",
    ]) -> Bool {
        paths.contains { FileManager.default.fileExists(atPath: $0) }
    }

    func locateBrew() -> URL? {
        for path in binaries.brewSearchPaths {
            if FileManager.default.isExecutableFile(atPath: path) {
                return URL(fileURLWithPath: path)
            }
        }
        return nil
    }

    // MARK: - rclone installation

    func installRcloneViaHomebrew() async throws {
        guard let brew = locateBrew() else {
            // Surface the failure in the state machine too (menu bar
            // failed-banner), not only as a thrown error the wizard sees.
            setRcloneFailed(DependencyError.brewNotFound)
            throw DependencyError.brewNotFound
        }
        setRcloneInstalling("Installing rclone with Homebrew ...")
        do {
            let outcome = try await Shell.run(brew, ["install", "rclone"], environment: ["PATH": Self.homebrewPath], timeout: 1_800)
            guard outcome.succeeded else {
                throw DependencyError.installFailed(RcloneError.tail(of: outcome.stderr, lines: 6))
            }
            await refresh()
        } catch {
            setRcloneFailed(error)
            throw error
        }
    }

    func installRcloneViaDownload() async throws {
        let host = URL(string: Brand.rcloneDownloadURL)?.host ?? Brand.rcloneDownloadURL
        setRcloneInstalling("Contacting \(host) ...")
        do {
            let arch = System.cpuArch
            let version = try await latestRcloneVersion()
            let zipName = "rclone-v\(version)-osx-\(arch).zip"
            let base = "\(Brand.rcloneDownloadURL)/v\(version)"

            setRcloneInstalling("Downloading rclone \(version) (\(arch)) ...")
            let zipURL = URL(string: "\(base)/\(zipName)")!
            let (data, response) = try await session.data(from: zipURL)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw DependencyError.downloadFailed("HTTP error fetching \(zipName)")
            }

            // rclone publishes MD5SUMS per release; verified over HTTPS.
            setRcloneInstalling("Verifying checksum ...")
            if let expected = try await expectedMD5(base: base, file: zipName) {
                let actual = Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
                guard actual == expected.lowercased() else {
                    throw DependencyError.checksumMismatch(expected: expected, actual: actual)
                }
            }

            setRcloneInstalling("Extracting ...")
            let binaryURL = try await extractRcloneBinary(zipData: data, into: managedBinDirectory)
            // The copy we run is our own local download; clearing the
            // quarantine flag keeps Gatekeeper from blocking the CLI.
            try? await Shell.run(binaries.xattr, ["-dr", "com.apple.quarantine", binaryURL.path], timeout: 15)
            await refresh()
        } catch {
            setRcloneFailed(error)
            throw error
        }
    }

    func updateManagedRclone() async throws {
        guard let url = rcloneURL, url.deletingLastPathComponent() == managedBinDirectory else {
            throw DependencyError.notManagedBinary
        }
        setRcloneInstalling("Running rclone selfupdate ...")
        do {
            let outcome = try await Shell.run(url, ["selfupdate"], timeout: 600)
            guard outcome.succeeded else {
                throw DependencyError.installFailed(RcloneError.tail(of: outcome.stderr, lines: 6))
            }
            await refresh()
        } catch {
            setRcloneFailed(error)
            throw error
        }
    }

    func latestRcloneVersion() async throws -> String {
        let url = URL(string: "\(Brand.rcloneDownloadURL)/version.txt")!
        let (data, _) = try await session.data(from: url)
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("rclone v") else {
            throw DependencyError.downloadFailed("unexpected version response: \(text)")
        }
        return String(text.dropFirst("rclone v".count))
    }

    private func expectedMD5(base: String, file: String) async throws -> String? {
        let url = URL(string: "\(base)/MD5SUMS")!
        let (data, _) = try await session.data(from: url)
        let text = String(decoding: data, as: UTF8.self)
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, parts[1] == file {
                return parts[0]
            }
        }
        return nil
    }

    /// Unzips the release archive and moves the binary into the managed bin
    /// directory (mode 755). Replacing a running binary is fine: POSIX
    /// allows unlink of a file that is currently executing.
    func extractRcloneBinary(zipData: Data, into destination: URL) async throws -> URL {
        let fm = FileManager.default
        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(Brand.appName.lowercased())-rclone-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }

        let zipPath = workDir.appendingPathComponent("rclone.zip")
        try zipData.write(to: zipPath)

        let outcome = try await Shell.run(binaries.unzip, ["-oq", zipPath.path, "-d", workDir.path], timeout: 120)
        guard outcome.succeeded else {
            throw DependencyError.installFailed("unzip failed: \(RcloneError.tail(of: outcome.stderr, lines: 4))")
        }

        // The archive contains rclone-v<version>-osx-<arch>/rclone
        let contents = (try? fm.contentsOfDirectory(atPath: workDir.path)) ?? []
        guard let folder = contents.first(where: { $0.hasPrefix("rclone-v") }),
              let binaryPath = try? fm.contentsOfDirectory(atPath: workDir.appendingPathComponent(folder).path).first(where: { $0 == "rclone" }) else {
            throw DependencyError.installFailed("rclone binary not found in the archive")
        }
        let extracted = workDir.appendingPathComponent(folder).appendingPathComponent(binaryPath)

        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: destination.path)
        let target = destination.appendingPathComponent("rclone")
        if fm.fileExists(atPath: target.path) {
            try fm.removeItem(at: target)
        }
        try fm.moveItem(at: extracted, to: target)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
        return target
    }

    // MARK: - FUSE-T installation

    func installFuseT() async throws {
        setFuseTInstalling("Finding the latest FUSE-T release ...")
        do {
            let pkgURL = try await latestFuseTPkgURL()
            setFuseTInstalling("Downloading FUSE-T ...")
            let (data, response) = try await session.data(from: pkgURL)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw DependencyError.downloadFailed("HTTP error fetching \(pkgURL.lastPathComponent)")
            }
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent(pkgURL.lastPathComponent)
            try data.write(to: temp)

            setFuseTInstalling("Installing FUSE-T (enter your Mac password) ...")
            try await PrivilegedRunner.run("installer -pkg \(PrivilegedRunner.shEscaped(temp.path)) -target /", osascriptPath: binaries.osascript)
            try? FileManager.default.removeItem(at: temp)
            await refresh()
        } catch {
            fuseTState = .failed(error.localizedDescription)
            throw error
        }
    }

    func latestFuseTPkgURL() async throws -> URL {
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/macos-fuse-t/fuse-t/releases/latest")!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 30
        let (data, _) = try await session.data(for: request)
        struct Release: Decodable {
            struct Asset: Decodable {
                let name: String
                let browserDownloadURL: String
                enum CodingKeys: String, CodingKey {
                    case name
                    case browserDownloadURL = "browser_download_url"
                }
            }
            let assets: [Asset]
        }
        let release = try JSONDecoder().decode(Release.self, from: data)
        guard let asset = release.assets.first(where: { $0.name.hasSuffix(".pkg") }) else {
            throw DependencyError.noPkgAsset
        }
        guard let url = URL(string: asset.browserDownloadURL) else {
            throw DependencyError.downloadFailed("invalid download URL in release asset")
        }
        return url
    }

    // MARK: - state plumbing

    private func setRcloneInstalling(_ step: String) { rcloneState = .installing(step: step) }
    private func setRcloneFailed(_ error: Error) { rcloneState = .failed(error.localizedDescription) }
    private func setFuseTInstalling(_ step: String) { fuseTState = .installing(step: step) }
}
