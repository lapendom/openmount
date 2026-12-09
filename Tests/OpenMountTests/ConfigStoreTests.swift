// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Testing
import Foundation
#if canImport(OpenMount)
@testable import OpenMount
#endif

@Suite
@MainActor
final class ConfigStoreTests {
    private func makeTempDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("openmount-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func roundtripPersistsDrivesAndSettings() throws {
        let directory = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        var drive = CloudDrive(
            name: "Google Drive",
            remoteName: "gdrive",
            provider: .googleDrive,
            mountPath: "/Volumes/Google Drive"
        )
        drive.crypt = CryptSettings(filenameEncryption: .obfuscate, directoryNameEncryption: false, usesFilenameSalt: true)
        drive.vfs.cacheMode = .writes
        drive.vfs.cacheMaxSizeGB = 12
        drive.readOnly = true

        let writer = ConfigStore(directory: directory)
        writer.upsert(drive)
        writer.settings.unmountAllOnQuit = true
        writer.settings.launchAtLogin = true

        let reader = ConfigStore(directory: directory)
        reader.load()
        #expect(reader.drives == [drive])
        #expect(reader.settings.unmountAllOnQuit)
        #expect(reader.settings.launchAtLogin)
    }

    @Test func loadWithMissingFileIsEmpty() {
        let directory = makeTempDirectory()
        let store = ConfigStore(directory: directory)
        store.load()
        #expect(store.drives.isEmpty)
        #expect(store.settings == AppSettings())
    }

    @Test func defaultsSurviveUnknownFutureFields() throws {
        let directory = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        // Simulates a v1 config written by a future version with new keys.
        let json = """
        {
          "version": 1,
          "drives": [
            {
              "id": "11111111-2222-3333-4444-555555555555",
              "name": "S3 Bucket",
              "remoteName": "s3bucket",
              "provider": "s3",
              "mountPath": "/Volumes/S3 Bucket",
              "mountAtLogin": false
            }
          ],
          "settings": { "someFutureKey": true }
        }
        """
        let fileURL = directory.appendingPathComponent("config.json")
        try Data(json.utf8).write(to: fileURL)

        let store = ConfigStore(directory: directory)
        store.load()
        #expect(store.drives.count == 1)
        #expect(store.drives.first?.provider == .s3)
        #expect(store.drives.first?.crypt == nil)
        #expect(store.drives.first?.backend == .auto)
        #expect(store.drives.first?.vfs.cacheMode == .full)
        #expect(!store.settings.unmountAllOnQuit)
    }

    @Test func uniqueRemoteNameDisambiguates() {
        let directory = makeTempDirectory()
        let store = ConfigStore(directory: directory)

        let first = store.uniqueRemoteName(base: "Google Drive")
        #expect(first == "google-drive")

        let drive = CloudDrive(name: "Google Drive", remoteName: first, provider: .googleDrive, mountPath: "/Volumes/Google Drive")
        store.upsert(drive)

        #expect(store.uniqueRemoteName(base: "Google Drive") == "google-drive-2")

        let second = CloudDrive(name: "Google Drive 2", remoteName: "google-drive-2", provider: .googleDrive, mountPath: "/Volumes/Google Drive 2")
        store.upsert(second)
        #expect(store.uniqueRemoteName(base: "Google Drive") == "google-drive-3")
    }

    @Test func uniqueVolumeNameDisambiguates() {
        let directory = makeTempDirectory()
        let store = ConfigStore(directory: directory)

        let first = store.uniqueVolumeName(base: "Backup")
        #expect(first == "Backup")

        let drive = CloudDrive(name: first, remoteName: "backup", provider: .sftp, mountPath: "/Volumes/Backup")
        store.upsert(drive)

        #expect(store.uniqueVolumeName(base: "Backup") == "Backup 2")
    }

    @Test func uniqueVolumeNameIsCaseInsensitive() {
        let directory = makeTempDirectory()
        let store = ConfigStore(directory: directory)

        let drive = CloudDrive(name: "Backup", remoteName: "backup", provider: .sftp, mountPath: "/Volumes/Backup")
        store.upsert(drive)

        // APFS default volumes are case-insensitive: "backup" is taken.
        #expect(store.uniqueVolumeName(base: "backup") == "backup 2")
        #expect(store.uniqueVolumeName(base: "BACKUP") == "BACKUP 2")
    }

    @Test func conflictingDriveMatchesCaseAndResolvedPaths() {
        let directory = makeTempDirectory()
        let store = ConfigStore(directory: directory)

        // A drive mounted under /private/var (the realpath of /var on
        // every macOS).
        let drive = CloudDrive(name: "D", remoteName: "d", provider: .sftp, mountPath: "/private/var/tmp/om-dup")
        store.upsert(drive)

        // The same path typed through the /var symlink collides.
        let asking = UUID()
        #expect(store.conflictingDrive(mountPath: "/var/tmp/om-dup", excluding: asking)?.id == drive.id)
        // Case-insensitive collision.
        #expect(store.conflictingDrive(mountPath: "/PRIVATE/VAR/TMP/OM-DUP", excluding: asking)?.id == drive.id)
        // A genuinely different path does not.
        #expect(store.conflictingDrive(mountPath: "/var/tmp/other", excluding: asking) == nil)
        // The drive itself never conflicts with its own path.
        #expect(store.conflictingDrive(mountPath: drive.mountPath, excluding: drive.id) == nil)
    }

    @Test func mountPathKeyFoldsCaseAndResolves() {
        #expect(MountPathKey.normalize("/Volumes/Google Drive") == MountPathKey.normalize("/volumes/google drive"))
        #expect(MountPathKey.normalize("/private/var/tmp/x") == MountPathKey.normalize("/var/tmp/x"))
        #expect(MountPathKey.normalize("/Volumes/A") != MountPathKey.normalize("/Volumes/B"))
    }

    @Test func removeDrive() {
        let directory = makeTempDirectory()
        let store = ConfigStore(directory: directory)
        let drive = CloudDrive(name: "X", remoteName: "x", provider: .s3, mountPath: "/Volumes/X")
        store.upsert(drive)
        store.remove(driveID: drive.id)
        #expect(store.drives.isEmpty)
    }

    // MARK: Multi-account fields (backward compatibility)

    @Test func legacyDrivesDecodeWithoutAccountFields() throws {
        let directory = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        // A v0.1.0 config: crypt enabled, no accountLabel, no cryptSectionName.
        let json = """
        {
          "version": 1,
          "drives": [
            {
              "id": "11111111-2222-3333-4444-555555555555",
              "name": "Google Drive",
              "remoteName": "gdrive",
              "provider": "googleDrive",
              "mountPath": "/Volumes/Google Drive",
              "crypt": {
                "filenameEncryption": "standard",
                "directoryNameEncryption": true,
                "usesFilenameSalt": false
              }
            }
          ],
          "settings": {}
        }
        """
        let fileURL = directory.appendingPathComponent("config.json")
        try Data(json.utf8).write(to: fileURL)

        let store = ConfigStore(directory: directory)
        store.load()
        let drive = store.drives.first
        #expect(drive?.accountLabel == nil)
        #expect(drive?.cryptSectionName == nil)
        #expect(drive?.cryptRemoteName == "gdrive_crypt")
        #expect(drive?.mountedRemote == "gdrive_crypt:")
    }

    @Test func accountLabelAndCryptSectionNameRoundTrip() throws {
        let directory = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        var drive = CloudDrive(
            name: "Google Drive 2",
            remoteName: "gdrive",
            provider: .googleDrive,
            mountPath: "/Volumes/Google Drive 2"
        )
        drive.accountLabel = "work@example.com"
        drive.cryptSectionName = "gdrive_crypt-2"
        drive.crypt = CryptSettings()
        drive.remotePath = "Photos"

        let writer = ConfigStore(directory: directory)
        writer.upsert(drive)

        let reader = ConfigStore(directory: directory)
        reader.load()
        #expect(reader.drives == [drive])
        #expect(reader.drives.first?.accountLabel == "work@example.com")
        #expect(reader.drives.first?.remotePath == "Photos")
        #expect(reader.drives.first?.cryptRemoteName == "gdrive_crypt-2")
        // Crypt drives mount the overlay; the subfolder applies inside it.
        #expect(reader.drives.first?.mountedRemote == "gdrive_crypt-2:")
    }

    @Test func legacyDrivesDecodeWithNilRemotePath() throws {
        let directory = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let drive = CloudDrive(name: "X", remoteName: "x", provider: .s3, mountPath: "/Volumes/X")
        let writer = ConfigStore(directory: directory)
        writer.upsert(drive)

        let reader = ConfigStore(directory: directory)
        reader.load()
        #expect(reader.drives.first?.remotePath == nil)
        #expect(reader.drives.first?.mountedRemote == "x:")
    }

    @Test func drivesWithoutAccountFieldsEncodeWithoutThem() throws {
        let directory = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let drive = CloudDrive(name: "X", remoteName: "x", provider: .s3, mountPath: "/Volumes/X")
        let writer = ConfigStore(directory: directory)
        writer.upsert(drive)

        let text = try String(contentsOf: directory.appendingPathComponent("config.json"), encoding: .utf8)
        #expect(!text.contains("accountLabel"))
        #expect(!text.contains("cryptSectionName"))
    }

    // MARK: Shared-remote queries and name allocation

    @Test func uniqueCryptRemoteNameKeepsLegacyNameWhenFree() {
        let store = ConfigStore(directory: makeTempDirectory())
        #expect(store.uniqueCryptRemoteName(remoteName: "gdrive") == "gdrive_crypt")
    }

    @Test func uniqueCryptRemoteNameSkipsTakenOverlays() {
        let store = ConfigStore(directory: makeTempDirectory())

        var legacy = CloudDrive(name: "Google Drive", remoteName: "gdrive", provider: .googleDrive, mountPath: "/Volumes/Google Drive")
        legacy.crypt = CryptSettings()
        store.upsert(legacy)

        var shared = CloudDrive(name: "Google Drive 2", remoteName: "gdrive", provider: .googleDrive, mountPath: "/Volumes/Google Drive 2")
        shared.crypt = CryptSettings()
        shared.cryptSectionName = "gdrive_crypt-2"
        store.upsert(shared)

        #expect(store.uniqueCryptRemoteName(remoteName: "gdrive") == "gdrive_crypt-3")
    }

    @Test func uniqueRemoteNameSkipsCryptOverlays() {
        let store = ConfigStore(directory: makeTempDirectory())

        var backup = CloudDrive(name: "Backup", remoteName: "backup", provider: .sftp, mountPath: "/Volumes/Backup")
        backup.crypt = CryptSettings()
        store.upsert(backup)

        // "backup" (base name) and "backup_crypt" (overlay) are both taken.
        #expect(store.uniqueRemoteName(base: "Backup_crypt") == "backup_crypt-2")
    }

    @Test func drivesSharingRemoteExcludesTheAskingDrive() {
        let store = ConfigStore(directory: makeTempDirectory())

        let a = CloudDrive(name: "Google Drive", remoteName: "gdrive", provider: .googleDrive, mountPath: "/Volumes/Google Drive")
        let b = CloudDrive(name: "Google Drive 2", remoteName: "gdrive", provider: .googleDrive, mountPath: "/Volumes/Google Drive 2")
        store.upsert(a)
        store.upsert(b)

        #expect(store.drivesSharingRemote("gdrive", excluding: a.id).map(\.id) == [b.id])

        store.remove(driveID: b.id)
        #expect(store.drivesSharingRemote("gdrive", excluding: a.id).isEmpty)
    }

    @Test func existingAccountsGroupsByRemoteAndPrefersALabel() {
        let store = ConfigStore(directory: makeTempDirectory())

        let a = CloudDrive(name: "Google Drive", remoteName: "gdrive", provider: .googleDrive, mountPath: "/Volumes/Google Drive")
        var b = CloudDrive(name: "Google Drive 2", remoteName: "gdrive", provider: .googleDrive, mountPath: "/Volumes/Google Drive 2")
        b.accountLabel = "work@example.com"
        var c = CloudDrive(name: "Personal", remoteName: "gdrive-personal", provider: .googleDrive, mountPath: "/Volumes/Personal")
        c.accountLabel = "me@example.com"
        let s3 = CloudDrive(name: "S3", remoteName: "s3x", provider: .s3, mountPath: "/Volumes/S3")
        store.upsert(a)
        store.upsert(b)
        store.upsert(c)
        store.upsert(s3)

        let accounts = store.existingAccounts(for: .googleDrive)
        #expect(accounts.count == 2)
        #expect(accounts[0].remoteName == "gdrive")
        #expect(accounts[0].label == "work@example.com")
        #expect(accounts[0].driveCount == 2)
        #expect(accounts[1].remoteName == "gdrive-personal")
        #expect(accounts[1].label == "me@example.com")
        #expect(accounts[1].driveCount == 1)
    }

    @Test func labelLessAccountsFallBackToTheFirstDriveName() {
        let store = ConfigStore(directory: makeTempDirectory())

        // Two v0.1.0-era accounts without labels: their picker rows must
        // still be distinguishable (first drive name, never a duplicate
        // "Saved account" placeholder).
        let a = CloudDrive(name: "Google Drive", remoteName: "gdrive", provider: .googleDrive, mountPath: "/Volumes/Google Drive")
        let c = CloudDrive(name: "Personal", remoteName: "gdrive-personal", provider: .googleDrive, mountPath: "/Volumes/Personal")
        store.upsert(a)
        store.upsert(c)

        let accounts = store.existingAccounts(for: .googleDrive)
        #expect(accounts.map(\.title) == ["Google Drive", "Personal"])
        #expect(accounts.map(\.firstDriveName) == ["Google Drive", "Personal"])
    }
}
