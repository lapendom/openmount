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
        #expect(Brand.tagline.contains("rclone"))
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
    }

    // MARK: Build-time parser contract

    /// scripts/brand.py reads Brand.swift at build time to stamp the
    /// app bundle's Info.plist. If someone breaks the machine-parsable
    /// `static let <name> = <literal>` format, this fails before a
    /// mis-branded bundle can ship.
    @Test func brandScriptParsesTheSameValuesSwiftSees() async throws {
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // BrandTests.swift -> OpenMountTests
            .deletingLastPathComponent()   // -> Tests
            .deletingLastPathComponent()   // -> repo root
            .appendingPathComponent("scripts/brand.py")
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
        ]
        for pair in stringConstants {
            let outcome = try await Shell.run(
                "/usr/bin/python3", [script.path, "value", pair.name], timeout: 15)
            #expect(outcome.succeeded)
            let value = outcome.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(value == pair.expected)
        }
    }
}
