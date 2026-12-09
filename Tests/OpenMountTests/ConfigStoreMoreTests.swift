// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Testing
import Foundation

#if canImport(OpenMount)
@testable import OpenMount
#endif

/// Remaining ConfigStore behaviors: account summary identity and title
/// fallbacks, the real default directory, load() branches (newer-version
/// warning, corrupt JSON), persist() failure tolerance, upsert's
/// replace-by-id branch, drive(id:), and cache directory paths.
@Suite
@MainActor
final class ConfigStoreMoreTests {
    private func makeTempDirectory() -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("openmount-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeDrive(name: String = "Drive", remoteName: String = "remote") -> CloudDrive {
        CloudDrive(name: name, remoteName: remoteName, provider: .s3, mountPath: "/Volumes/\(name)")
    }

    @Test func accountSummaryIdentityAndTitleFallbacks() {
        let labeled = ExistingAccount(remoteName: "gdrive-work", label: "Work", driveCount: 2, firstDriveName: "Docs")
        #expect(labeled.id == "gdrive-work")
        #expect(labeled.title == "Work")

        let legacy = ExistingAccount(remoteName: "gdrive-home", label: nil, driveCount: 1, firstDriveName: "Home Drive")
        #expect(legacy.title == "Home Drive")

        let bare = ExistingAccount(remoteName: "s3-bucket", label: nil, driveCount: 1, firstDriveName: nil)
        #expect(bare.title == "s3-bucket")
    }

    @Test func defaultDirectoryIsTheAppSupportRoot() {
        let dir = ConfigStore.defaultDirectory()
        #expect(dir.lastPathComponent == "OpenMount")
        #expect(FileManager.default.fileExists(atPath: dir.path))
    }

    @Test func loadToleratesConfigFromANewerVersion() throws {
        let directory = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let json = """
        {
          "version": 99,
          "drives": [
            {
              "id": "11111111-2222-3333-4444-555555555555",
              "name": "Future Drive",
              "remoteName": "future",
              "provider": "s3",
              "mountPath": "/Volumes/Future Drive"
            }
          ],
          "settings": {}
        }
        """
        try Data(json.utf8).write(to: directory.appendingPathComponent("config.json"))

        let store = ConfigStore(directory: directory)
        store.load()
        #expect(store.drives.count == 1)
        #expect(store.drives.first?.name == "Future Drive")
    }

    @Test func loadWithCorruptJSONFallsBackToDefaults() throws {
        let directory = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        try Data("not json at all {{{".utf8)
            .write(to: directory.appendingPathComponent("config.json"))

        let store = ConfigStore(directory: directory)
        store.load()
        #expect(store.drives.isEmpty)
        #expect(store.settings == AppSettings())
    }

    @Test func persistFailureKeepsInMemoryState() {
        // /dev/null cannot host a directory, so every write fails and the
        // catch branch must swallow the error without touching state.
        let store = ConfigStore(directory: URL(fileURLWithPath: "/dev/null/openmount-tests"))
        store.upsert(makeDrive())
        #expect(store.drives.count == 1)
    }

    @Test func upsertReplacesByIdAndAppendsNewDrives() {
        let directory = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigStore(directory: directory)

        var drive = makeDrive(name: "Original", remoteName: "r1")
        store.upsert(drive)
        #expect(store.drives.count == 1)

        drive.name = "Renamed"
        drive.mountPath = "/Volumes/Renamed"
        store.upsert(drive)
        #expect(store.drives.count == 1)
        #expect(store.drives.first?.name == "Renamed")

        let other = makeDrive(name: "Other", remoteName: "r2")
        store.upsert(other)
        #expect(store.drives.count == 2)
        #expect(store.drives.map(\.name) == ["Renamed", "Other"])
    }

    @Test func driveByIdFindsAndMisses() {
        let directory = makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ConfigStore(directory: directory)
        let drive = makeDrive()
        store.upsert(drive)

        #expect(store.drive(id: drive.id)?.remoteName == "remote")
        #expect(store.drive(id: UUID()) == nil)
    }

    @Test func driveCacheDirectoryShape() {
        let directory = makeTempDirectory()
        let store = ConfigStore(directory: directory)
        let id = UUID()

        let expected = directory.appendingPathComponent("cache/\(id.uuidString)", isDirectory: true)
        #expect(ConfigStore.driveCacheDirectory(root: directory, driveID: id) == expected)
        #expect(store.driveCacheDirectory(driveID: id) == expected)
    }

    /// Configs saved before the smooth-browsing defaults carry the OLD
    /// defaults explicitly (readChunkSizeMB 32, readAheadMB 256): loading
    /// migrates them so existing drives get thumbnail-sized reads
    /// without a manual edit. Custom values are preserved.
    /// Corrupt config: the file is moved aside, drives are NOT loaded,
    /// and persist is blocked until acknowledged.
    @Test func corruptConfigMovesAsideAndBlocksPersist() throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        // Write a corrupt config.
        try "not valid json {{{".data(using: .utf8)?
            .write(to: fx.root.appendingPathComponent("config.json"))

        let store = ConfigStore(directory: fx.root)
        store.load()

        // The corrupt file was moved aside.
        #expect(!FileManager.default.fileExists(
            atPath: fx.root.appendingPathComponent("config.json").path))
        #expect(FileManager.default.fileExists(
            atPath: fx.root.appendingPathComponent("config.json.corrupt").path))

        // Drives were NOT loaded.
        #expect(store.drives.isEmpty)

        // Persist is blocked (loadFailed = true).
        store.upsert(CloudDrive(
            name: "Should Not Persist", remoteName: "omremote",
            provider: .googleDrive, mountPath: "/tmp/should-not-persist"))
        #expect(!FileManager.default.fileExists(
            atPath: fx.root.appendingPathComponent("config.json").path))

        // Acknowledge and persist works again.
        store.acknowledgeLoadFailure()
        // Trigger a persist via mutation.
        store.upsert(CloudDrive(
            name: "After Ack", remoteName: "omremote",
            provider: .googleDrive, mountPath: "/tmp/after-ack"))
        #expect(FileManager.default.fileExists(
            atPath: fx.root.appendingPathComponent("config.json").path))
    }

    @Test func loadMigratesTheOldChunkAndReadAheadDefaults() throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let store = ConfigStore(directory: fx.root)
        let old = """
        {
          "version": 1,
          "settings": {
            "launchAtLogin": false,
            "remountOnWake": true,
            "showCacheUsage": true,
            "unmountAllOnQuit": false
          },
          "drives": [
            {
              "id": "11111111-1111-1111-1111-111111111111",
              "name": "Legacy",
              "remoteName": "omremote",
              "provider": "googleDrive",
              "mountPath": "/tmp/legacy-mount",
              "backend": "auto",
              "extraArguments": "",
              "mountAtLogin": true,
              "readOnly": false,
              "vfs": {
                "cacheMode": "full",
                "readChunkSizeMB": 32,
                "readAheadMB": 256
              }
            }
          ]
        }
        """
        try old.data(using: .utf8)?.write(to: fx.root.appendingPathComponent("config.json"))
        store.load()
        let drive = store.drives.first { $0.name == "Legacy" }
        #expect(drive != nil)
        #expect(drive?.vfs.readChunkSizeMB == 1)
        #expect(drive?.vfs.readAheadMB == nil)
        #expect(drive?.vfs.cacheMode == .full)
    }

}
