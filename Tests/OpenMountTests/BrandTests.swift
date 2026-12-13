// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Foundation
import Testing
#if canImport(OpenMount)
@testable import OpenMount
#endif

/// Locks the Brand surface. Two jobs:
/// 1. Every Brand constant is referenced and asserted here, so an
///    accidental identity change surfaces in review, and the constants
///    stay covered by the coverage gate.
/// 2. The build-time parser (scripts/brand.py) is verified to extract
///    the same values Swift sees, so Makefile Info.plist stamping can
///    never drift from the runtime identity.
struct BrandTests {

    // MARK: Identity

    @Test func identityDefaults() {
        #expect(Brand.appName == "OpenMount")
        #expect(Brand.bundleIdentifier == "org.openmount.app")
        #expect(Brand.license == "MIT")
        #expect(Brand.copyright == "Copyright (c) 2026 OpenMount contributors")
        #expect(Brand.tagline.contains("rclone")) // ui-strings:allow - a word of Brand's tagline, not catalog copy
        #expect(Brand.repositoryURL.hasPrefix("https://"))
    }

    // MARK: Filesystem identity

    @Test func filesystemIdentityDefaults() {
        #expect(Brand.nfsServerName == "OpenMount")
        #expect(Brand.supportDirectoryName == "OpenMount")
        #expect(Brand.logSubsystem == "org.openmount.app")
        // The mount spec server name and the hosts alias must agree:
        // Finder shows the alias, rclone serves under the same name.
        #expect(Brand.nfsServerName == Brand.supportDirectoryName)
    }

    // MARK: Product defaults

    @Test func defaultTunables() {
        #expect(Brand.defaultCacheMaxSizeGB == 5)
        #expect(Brand.defaultCacheMaxAgeHours == 24)
        #expect(Brand.defaultDirCacheTimeMinutes == 30)
        #expect(Brand.defaultReadChunkSizeMB == 1)
        #expect(Brand.defaultBufferSizeMB == 2)
        #expect(Brand.defaultNFSTimeoutSeconds == 60)
        #expect(Brand.defaultNFSRetrans == 2)
        #expect(Brand.defaultWriteBackSeconds == 5)
        #expect(Brand.defaultDrainDeadlineSeconds == 60)
        #expect(Brand.quitDrainDeadlineSeconds == 10)
        #expect(Brand.defaultMountWaitSeconds == 180)
    }

    // MARK: Fork capabilities

    @Test func forkCapabilityDefaults() {
        #expect(Brand.promptsForAdministrator == true)
    }

    @Test func freeBuildOffersFuseInstaller() {
        #expect(Brand.offersFuseInstaller == true)
    }

    @Test func freeBuildDoesNotBundleRclone() {
        #expect(Brand.bundlesRclone == false)
        #expect(Brand.bundledRclonePath == "Contents/MacOS/rclone")
    }

    @Test func freeBuildOffersFuseEngine() {
        #expect(Brand.offersFuseEngine == true)
    }

    @Test func freeBuildKeepsMountsAliveOnQuitByDefault() {
        #expect(Brand.unmountAllOnQuitByDefault == false)
    }

    @Test func freeBuildMountsUnderSystemVolumesByDefault() {
        #expect(Brand.mountPointsInAppContainer == false)
    }

    // MARK: Build-time parser contract

    /// scripts/brand.py reads Brand.swift at build time to stamp the
    /// app bundle's Info.plist. If someone breaks the machine-parsable
    /// `static let <name> = <literal>` format, this fails before a
    /// mis-branded bundle can ship.
    @Test func brandScriptParsesTheSameValuesSwiftSees() async throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // BrandTests.swift -> OpenMountTests
            .deletingLastPathComponent()   // -> Tests
            .deletingLastPathComponent()   // -> repo root
        let script = repoRoot.appendingPathComponent("scripts/brand.py")
        let brandFile = repoRoot.appendingPathComponent("Sources/OpenMountCore/Services/Brand.swift")
        #expect(FileManager.default.fileExists(atPath: script.path))

        let stringConstants: [(name: String, expected: String)] = [
            ("appName", Brand.appName),
            ("bundleIdentifier", Brand.bundleIdentifier),
            ("nfsServerName", Brand.nfsServerName),
            ("supportDirectoryName", Brand.supportDirectoryName),
            ("logSubsystem", Brand.logSubsystem),
            ("rcloneDownloadURL", Brand.rcloneDownloadURL),
            ("repositoryURL", Brand.repositoryURL),
            ("copyright", Brand.copyright),
            ("license", Brand.license),
            ("tagline", Brand.tagline),
            ("bundledRclonePath", Brand.bundledRclonePath),
        ]
        for pair in stringConstants {
            let outcome = try await Shell.run(
                "/usr/bin/python3", [script.path, "value", pair.name], timeout: 30)
            #expect(outcome.succeeded)
            let value = outcome.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(value == pair.expected)
        }

        let intConstants: [(name: String, expected: Int)] = [
            ("defaultCacheMaxSizeGB", Brand.defaultCacheMaxSizeGB),
            ("defaultCacheMaxAgeHours", Brand.defaultCacheMaxAgeHours),
            ("defaultDirCacheTimeMinutes", Brand.defaultDirCacheTimeMinutes),
            ("defaultReadChunkSizeMB", Brand.defaultReadChunkSizeMB),
            ("defaultBufferSizeMB", Brand.defaultBufferSizeMB),
            ("defaultNFSTimeoutSeconds", Brand.defaultNFSTimeoutSeconds),
            ("defaultNFSRetrans", Brand.defaultNFSRetrans),
            ("defaultWriteBackSeconds", Brand.defaultWriteBackSeconds),
            ("defaultDrainDeadlineSeconds", Brand.defaultDrainDeadlineSeconds),
            ("quitDrainDeadlineSeconds", Brand.quitDrainDeadlineSeconds),
            ("defaultMountWaitSeconds", Brand.defaultMountWaitSeconds),
        ]
        for pair in intConstants {
            let outcome = try await Shell.run(
                "/usr/bin/python3", [script.path, "value", pair.name], timeout: 30)
            #expect(outcome.succeeded)
            let value = outcome.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(value == String(pair.expected))
        }

        let expectedKeys = (stringConstants.map(\.name) + intConstants.map(\.name)).sorted()
        #expect(expectedKeys.count == 22)

        // Verify brand.py parses the exact same key set (no silent drop or drift).
        let inspectCode = """
        import importlib.util, sys
        spec = importlib.util.spec_from_file_location("brand", sys.argv[1])
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        print("\\n".join(sorted(mod.constants().keys())))
        """
        let keysOutcome = try await Shell.run(
            "/usr/bin/python3", ["-c", inspectCode, script.path], timeout: 30)
        #expect(keysOutcome.succeeded)
        let parsedKeys = keysOutcome.stdout
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .sorted()
        #expect(parsedKeys == expectedKeys)

        let boolConstants: [(name: String, expected: Bool)] = [
            ("promptsForAdministrator", Brand.promptsForAdministrator),
            ("offersFuseInstaller", Brand.offersFuseInstaller),
            ("bundlesRclone", Brand.bundlesRclone),
            ("offersFuseEngine", Brand.offersFuseEngine),
            ("unmountAllOnQuitByDefault", Brand.unmountAllOnQuitByDefault),
            ("mountPointsInAppContainer", Brand.mountPointsInAppContainer),
        ]
        let expectedDeclaredKeys = (expectedKeys + boolConstants.map(\.name)).sorted()
        #expect(expectedDeclaredKeys.count == 28)

        // Verify every `static let` declared in Brand.swift is covered above.
        let brandSource = try String(contentsOf: brandFile, encoding: .utf8)
        let declRegex = try NSRegularExpression(pattern: #"\bstatic\s+let\s+(\w+)\b"#)
        var declaredKeys: [String] = []
        for rawLine in brandSource.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("//") { continue }
            let nsLine = trimmed as NSString
            let range = NSRange(location: 0, length: nsLine.length)
            for match in declRegex.matches(in: trimmed, range: range) {
                declaredKeys.append(nsLine.substring(with: match.range(at: 1)))
            }
        }
        #expect(declaredKeys.sorted() == expectedDeclaredKeys)
    }

    @Test func brandScriptComputesMonotonicBuildNumbers() async throws {
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("scripts/brand.py")

        let cases: [(input: String, expected: String)] = [
            ("0.6.0", "600"),
            ("v0.6.1", "601"),
            ("1.0.0", "10000"),
            ("0.0.0-dev20261212", "2"),
        ]
        for pair in cases {
            let outcome = try await Shell.run(
                "/usr/bin/python3", [script.path, "build-number", pair.input], timeout: 30)
            #expect(outcome.succeeded)
            let value = outcome.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(value == pair.expected)
        }

        let bad = try await Shell.run(
            "/usr/bin/python3", [script.path, "build-number", "not-a-version"], timeout: 30)
        #expect(!bad.succeeded)
    }
}
