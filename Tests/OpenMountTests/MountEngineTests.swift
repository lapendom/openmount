import Testing
import Foundation

#if canImport(OpenMount)
@testable import OpenMount
#endif

/// Tests for the engine protocol layer: the registry, the capability
/// queries, and the argument builders for each engine. These test
/// the engine implementations directly (not through RcloneService's
/// if/else branches, which are the legacy path).
@Suite
struct MountEngineTests {

    // MARK: - Registry

    @Test func registryContainsBothEngines() {
        let engines = MountEngineRegistry.allEngines
        #expect(engines.count == 2)
        #expect(engines.contains { $0.backend == .nfs })
        #expect(engines.contains { $0.backend == .fuse })
    }

    @Test func registryResolvesByBackend() {
        #expect(MountEngineRegistry.engine(for: .nfs) is NFSEngine)
        #expect(MountEngineRegistry.engine(for: .fuse) is FUSEEngine)
    }

    @Test func registryResolveHandlesAuto() {
        let drive = CloudDrive(
            name: "Test", remoteName: "omremote", provider: .googleDrive,
            mountPath: "/tmp/test")
        // .auto resolves to .nfs (the default)
        let engine = MountEngineRegistry.resolve(for: drive)
        #expect(engine is NFSEngine)
    }

    // MARK: - Capabilities

    @Test func nfsCapabilities() {
        let engine = NFSEngine()
        #expect(engine.supports(.networkVolume))
        #expect(engine.supports(.kextless))
        #expect(engine.supports(.survivesAppRestart))
        #expect(!engine.supports(.localDisk))
        #expect(!engine.supports(.extendedAttributes))
    }

    @Test func fuseCapabilities() {
        let engine = FUSEEngine()
        #expect(engine.supports(.localDisk))
        #expect(engine.supports(.extendedAttributes))
        #expect(!engine.supports(.kextless))
        #expect(!engine.supports(.networkVolume))
    }

    // MARK: - Display names

    @Test func engineDisplayNames() {
        #expect(NFSEngine().displayName.contains("NFS"))
        #expect(FUSEEngine().displayName.contains("FUSE"))
    }

    // MARK: - Argument building

    @Test func nfsBuildArgumentsContainServeNFS() {
        let drive = CloudDrive(
            name: "Test Drive", remoteName: "omremote", provider: .googleDrive,
            mountPath: "/tmp/test-drive")
        let engine = NFSEngine()
        let args = engine.buildArguments(
            drive: drive, configPath: "/tmp/rclone.conf",
            logFile: "/tmp/log", cacheDir: "/tmp/cache")
        #expect(args.contains("serve"))
        #expect(args.contains("nfs"))
        #expect(args.contains("omremote:"))
        #expect(args.contains("--addr"))
        #expect(!args.contains("--volname"))  // NFS doesn't use --volname
        #expect(!args.contains("--noapplexattr"))  // FUSE-only flag
        #expect(!args.contains("-o"))  // soft-mount options ride on mount_nfs, not rclone
    }

    @Test func fuseBuildArgumentsContainMount() {
        let drive = CloudDrive(
            name: "Test Drive", remoteName: "omremote", provider: .googleDrive,
            mountPath: "/tmp/test-drive")
        let engine = FUSEEngine()
        let args = engine.buildArguments(
            drive: drive, configPath: "/tmp/rclone.conf",
            logFile: "/tmp/log", cacheDir: "/tmp/cache")
        #expect(args.contains("mount"))
        #expect(args.contains("omremote:"))
        #expect(args.contains("/tmp/test-drive"))
        #expect(args.contains("--volname"))
        #expect(args.contains("Test Drive"))
        #expect(args.contains("--noapplexattr"))  // FUSE-only flag is present
        #expect(args.contains("-o"))  // soft-mount options on the rclone command
    }

    @Test func readOnlyDrivesAppendTheFlag() {
        var drive = CloudDrive(
            name: "RO", remoteName: "omremote", provider: .googleDrive,
            mountPath: "/tmp/ro")
        drive.readOnly = true

        let nfsArgs = NFSEngine().buildArguments(
            drive: drive, configPath: "/conf", logFile: "/log", cacheDir: "/cache")
        #expect(nfsArgs.contains("--read-only"))

        let fuseArgs = FUSEEngine().buildArguments(
            drive: drive, configPath: "/conf", logFile: "/log", cacheDir: "/cache")
        #expect(fuseArgs.contains("--read-only"))
    }

    @Test func extraArgumentsAreAppended() {
        var drive = CloudDrive(
            name: "Extra", remoteName: "omremote", provider: .googleDrive,
            mountPath: "/tmp/extra")
        drive.extraArguments = "--vfs-read-chunk-streams 4"

        let args = NFSEngine().buildArguments(
            drive: drive, configPath: "/conf", logFile: "/log", cacheDir: "/cache")
        #expect(args.contains("--vfs-read-chunk-streams"))
        #expect(args.contains("4"))
    }

    // MARK: - VFSSettings

    @Test func vfsSettingsDefaultToSmoothBrowsing() {
        let vfs = VFSSettings()
        #expect(vfs.readChunkSizeMB == 1)
        #expect(vfs.readAheadMB == nil)
        #expect(vfs.writeBackSeconds == 5)
        #expect(vfs.dirCacheTimeMinutes == 30)
    }

    @MainActor
    @Test func vfsSettingsMigrationFromLegacy() throws {
        // Old configs carry the old defaults (chunk 32, read-ahead 256).
        // The decoder remaps them to the smooth values.
        let json = """
        {
          "version": 1,
          "settings": {
            "launchAtLogin": false, "remountOnWake": true,
            "showCacheUsage": true, "unmountAllOnQuit": false
          },
          "drives": [
            {
              "id": "11111111-1111-1111-1111-111111111111",
              "name": "Legacy", "remoteName": "omremote",
              "provider": "googleDrive", "mountPath": "/tmp/legacy",
              "backend": "auto", "extraArguments": "",
              "mountAtLogin": true, "readOnly": false,
              "vfs": {
                "cacheMode": "full",
                "readChunkSizeMB": 32,
                "readAheadMB": 256
              }
            }
          ]
        }
        """
        let fx = Fixtures()
        defer { fx.cleanup() }
        try json.data(using: .utf8)?.write(
            to: fx.root.appendingPathComponent("config.json"))
        let store = ConfigStore(directory: fx.root)
        store.load()
        let drive = store.drives.first { $0.name == "Legacy" }
        #expect(drive?.vfs.readChunkSizeMB == 1)
        #expect(drive?.vfs.readAheadMB == nil)
    }

    // MARK: - MountBackend

    @Test func mountBackendAutoResolvesToNFS() {
        #expect(MountBackend.auto.resolved == .nfs)
        #expect(MountBackend.nfs.resolved == .nfs)
        #expect(MountBackend.fuse.resolved == .fuse)
    }

    // MARK: - Engine start delegation

    /// The engines' start() delegates to RcloneService.startMount().
    /// This exercises the delegation path with the fake-binary harness.
    @MainActor
    @Test func nfsEngineStartDelegatesToRcloneService() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = CloudDrive(
            name: "Engine Test", remoteName: "omremote", provider: .googleDrive,
            mountPath: fx.root.appendingPathComponent("Vol").path)

        // Build a fake rclone that announces the NFS port.
        let script = """
        #!/bin/bash
        echo "$@" >> "\(fx.root.path)/rclone-calls.log"
        case "$*" in
          *" serve nfs "*)
            log=""
            prev=""
            for a in "$@"; do
              if [ "$prev" = "--log-file" ]; then log="$a"; fi
              prev="$a"
            done
            echo "NOTICE : Serving remote control on http://127.0.0.1:4242/" >> "$log"
            echo "NOTICE : NFS Server running at 127.0.0.1:4242/" >> "$log"
            _om_wait=0
            while [ $_om_wait -lt 3000 ]; do
              [ -f "\(fx.root.path)/unmounted-flag" ] && exit 0
              sleep 0.1
              _om_wait=$((_om_wait + 1))
            done
            exit 0
            ;;
          *)
            exit 0
            ;;
        esac
        """
        let binaries = fx.fakeBinaries([
            "rclone": script,
            "mount_nfs": "#!/bin/bash\ntouch \"\(fx.root.path)/mounted-Vol\"\nexit 0",
            "mount": "#!/bin/bash\nexit 0",
            "diskutil": "#!/bin/bash\ntouch \"\(fx.root.path)/unmounted-flag\"\nexit 0",
        ])
        let rclone = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: binaries)
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))

        let engine = NFSEngine()
        let spawn = try await engine.start(
            drive: drive,
            backend: .nfs,
            rc: RCCredentials(user: "u", password: "p"),
            logFile: fx.root.appendingPathComponent("test.log"),
            rclone: rclone
        ) { _ in }

        #expect(spawn.process.isRunning)
        spawn.process.terminate()
    }

    /// The FUSE engine's start() delegates to RcloneService.startMount()
    /// with the fuse backend.
    @MainActor
    @Test func fuseEngineStartDelegatesToRcloneService() async throws {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let drive = CloudDrive(
            name: "FUSE Test", remoteName: "omremote", provider: .googleDrive,
            mountPath: fx.root.appendingPathComponent("FUSEVol").path)

        // Build a fake rclone that handles the mount command.
        let script = """
        #!/bin/bash
        echo "$@" >> "\(fx.root.path)/rclone-calls.log"
        case "$*" in
          *" mount "*)
            log=""
            prev=""
            for a in "$@"; do
              if [ "$prev" = "--log-file" ]; then log="$a"; fi
              prev="$a"
            done
            echo "NOTICE : Serving remote control on http://127.0.0.1:4243/" >> "$log"
            _om_wait=0
            while [ $_om_wait -lt 3000 ]; do
              [ -f "\(fx.root.path)/unmounted-flag" ] && exit 0
              sleep 0.1
              _om_wait=$((_om_wait + 1))
            done
            exit 0
            ;;
          *)
            exit 0
            ;;
        esac
        """
        let binaries = fx.fakeBinaries([
            "rclone": script,
            "mount": "#!/bin/bash\necho \"omremote: on \(fx.root.path)/FUSEVol (fuse): mounted\"\nexit 0",
            "diskutil": "#!/bin/bash\ntouch \"\(fx.root.path)/unmounted-flag\"\nexit 0",
        ])
        let rclone = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: binaries)
        await rclone.updateBinary(fx.root.appendingPathComponent("fake-bin/rclone"))

        let engine = FUSEEngine()
        let spawn = try await engine.start(
            drive: drive,
            backend: .fuse,
            rc: RCCredentials(user: "u", password: "p"),
            logFile: fx.root.appendingPathComponent("fuse-test.log"),
            rclone: rclone
        ) { _ in }

        #expect(spawn.process.isRunning)
        spawn.process.terminate()
    }

    /// The NFS engine's readAhead branch (NFS passes it to rclone serve).
    @Test func nfsBuildArgumentsWithReadAhead() {
        var drive = CloudDrive(
            name: "RA", remoteName: "omremote", provider: .googleDrive,
            mountPath: "/tmp/nfs-ra")
        drive.vfs.readAheadMB = 32
        let args = NFSEngine().buildArguments(
            drive: drive, configPath: "/conf", logFile: "/log", cacheDir: "/cache")
        #expect(args.contains("--vfs-read-ahead"))
        #expect(args.contains("32M"))
    }

    /// The FUSE engine's readAhead and extraArguments branches.
    @Test func fuseBuildArgumentsWithReadAheadAndExtra() {
        var drive = CloudDrive(
            name: "RA", remoteName: "omremote", provider: .googleDrive,
            mountPath: "/tmp/ra")
        drive.vfs.readAheadMB = 64
        drive.extraArguments = "--vfs-read-chunk-streams 8"

        let args = FUSEEngine().buildArguments(
            drive: drive, configPath: "/conf", logFile: "/log", cacheDir: "/cache")
        #expect(args.contains("--vfs-read-ahead"))
        #expect(args.contains("64M"))
        #expect(args.contains("--vfs-read-chunk-streams"))
        #expect(args.contains("8"))
    }

    @Test func mountBackendDisplayNames() {
        #expect(MountBackend.nfs.displayName.contains("NFS"))
        #expect(MountBackend.fuse.displayName.contains("FUSE"))
        #expect(!MountBackend.auto.displayName.isEmpty)
    }
}
