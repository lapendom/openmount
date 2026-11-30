import Testing
import Foundation
#if canImport(OpenMountCore)
@testable import OpenMountCore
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

    @Test func removeDrive() {
        let directory = makeTempDirectory()
        let store = ConfigStore(directory: directory)
        let drive = CloudDrive(name: "X", remoteName: "x", provider: .s3, mountPath: "/Volumes/X")
        store.upsert(drive)
        store.remove(driveID: drive.id)
        #expect(store.drives.isEmpty)
    }
}
