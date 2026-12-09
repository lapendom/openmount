// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Testing
import Foundation
#if canImport(OpenMount)
@testable import OpenMount
#endif

/// Mount engine and streaming settings: backend display/resolution
/// metadata, VFS mode presets, and filename encryption choices as shown
/// in the wizard and settings UI.
@Suite
struct MountConfigMoreTests {

    // MARK: MountBackend

    @Test(arguments: [
        (MountBackend.auto, "Automatic (NFS)", "NFS by default. Works on every Mac with no kernel extensions and no extra software.", ResolvedBackend.nfs),
        (MountBackend.nfs, "NFS (kext-less)", "rclone nfsmount: kext-less, unprivileged, no dependencies. Appears as a network volume in Finder.", ResolvedBackend.nfs),
        (MountBackend.fuse, "FUSE (FUSE-T / macFUSE)", "rclone mount over FUSE-T or macFUSE. Appears as a local disk. Requires a FUSE implementation to be installed.", ResolvedBackend.fuse),
    ])
    func backendMetadataAndResolution(backend: MountBackend, name: String, explanation: String, resolved: ResolvedBackend) {
        #expect(backend.displayName == name)
        #expect(backend.explanation == explanation)
        #expect(backend.resolved == resolved)
    }

    @Test func backendsAreIdentifiedByRawValue() {
        #expect(MountBackend.allCases.map(\.id) == ["auto", "nfs", "fuse"])
        #expect(MountBackend.allCases.map(\.rawValue) == MountBackend.allCases.map(\.id))
    }

    @Test func resolvedBackendRoundTripsThroughCodable() throws {
        let encoded = try JSONEncoder().encode(ResolvedBackend.fuse)
        #expect(try JSONDecoder().decode(ResolvedBackend.self, from: encoded) == .fuse)
    }

    // MARK: VFSMode

    @Test(arguments: [
        (VFSMode.minimal, "Minimal", "Files stream straight from the cloud; only files being written are spooled. Lowest disk usage, but writes can be slow on NFS mounts."),
        (VFSMode.writes, "Writes", "All files opened for writing are cached and uploaded in the background. Reads still stream."),
        (VFSMode.full, "Full", "Reads and writes are cached locally, so recently used files open instantly and large media streams smoothly. Recommended."),
    ])
    func vfsModeMetadata(mode: VFSMode, name: String, explanation: String) {
        #expect(mode.displayName == name)
        #expect(mode.explanation == explanation)
        #expect(mode.id == mode.rawValue)
    }

    @Test func vfsModesListAllThreePresets() {
        #expect(VFSMode.allCases == [.minimal, .writes, .full])
    }

    // MARK: VFSSettings

    /// The safe-SSD defaults: full cache with a 5 GB cap and 24 h max age.
    @Test func vfsSettingsDefaults() {
        let settings = VFSSettings()
        #expect(settings.cacheMode == .full)
        #expect(settings.cacheMaxSizeGB == 5)
        #expect(settings.cacheMaxAgeHours == 24)
        #expect(settings.dirCacheTimeMinutes == 30)
        #expect(settings.readChunkSizeMB == 1)
        #expect(settings.readAheadMB == nil)
        #expect(settings.writeBackSeconds == 5)
        #expect(settings.ignoreAppleXattr)
    }

    /// nil tunables ("no limit") are omitted from the JSON by the
    /// encoder, and the decoder coalesces missing keys back to the
    /// defaults: the unlimited flags do NOT survive a persist/reload
    /// cycle. Pinned here so any change to that behavior is deliberate.
    @Test func vfsSettingsPersistedNilTunablesReloadAsDefaults() throws {
        var settings = VFSSettings()
        settings.cacheMode = .writes
        settings.cacheMaxSizeGB = nil
        settings.cacheMaxAgeHours = nil
        settings.dirCacheTimeMinutes = 60
        settings.readChunkSizeMB = 64
        settings.readAheadMB = nil
        settings.writeBackSeconds = 15
        settings.ignoreAppleXattr = false

        let decoded = try JSONDecoder().decode(VFSSettings.self, from: JSONEncoder().encode(settings))
        #expect(decoded.cacheMode == .writes)
        #expect(decoded.cacheMaxSizeGB == 5)
        #expect(decoded.cacheMaxAgeHours == 24)
        #expect(decoded.dirCacheTimeMinutes == 60)
        #expect(decoded.readChunkSizeMB == 64)
        #expect(decoded.readAheadMB == nil)
        #expect(decoded.writeBackSeconds == 15)
        #expect(decoded.ignoreAppleXattr == false)
    }

    // MARK: FilenameEncryption and CryptSettings

    @Test(arguments: [
        (FilenameEncryption.off, "Off (file names in clear)"),
        (FilenameEncryption.standard, "Standard (encrypt names)"),
        (FilenameEncryption.obfuscate, "Obfuscate (lightly obscured names)"),
    ])
    func filenameEncryptionMetadata(mode: FilenameEncryption, name: String) {
        #expect(mode.displayName == name)
        #expect(mode.id == mode.rawValue)
    }

    @Test func filenameEncryptionListsAllThreeModes() {
        #expect(FilenameEncryption.allCases == [.off, .standard, .obfuscate])
    }

    @Test func cryptSettingsDefaultsToStandardWithDirectoryNameEncryption() {
        let settings = CryptSettings()
        #expect(settings.filenameEncryption == .standard)
        #expect(settings.directoryNameEncryption)
        #expect(!settings.usesFilenameSalt)
    }

    @Test func cryptSettingsCodableRoundTrip() throws {
        let settings = CryptSettings(
            filenameEncryption: .obfuscate,
            directoryNameEncryption: false,
            usesFilenameSalt: true
        )
        let decoded = try JSONDecoder().decode(CryptSettings.self, from: JSONEncoder().encode(settings))
        #expect(decoded == settings)
    }
}
