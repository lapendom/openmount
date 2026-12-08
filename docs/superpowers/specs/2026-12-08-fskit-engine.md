# FSKit Engine Design (the local-disk presentation layer)

Date: 2026-12-08
Status: Milestone 0 in progress
Goal: OpenMount drives appear as REAL LOCAL DISKS (MNT_LOCAL, local-disk
icon, Disk Arbitration, accepted by apps that refuse network volumes)
with NO kernel extension, on macOS 26+, via Apple's FSKit.

## Why

Every competitor either uses a kext (macFUSE), File Provider (a synced
folder in ~/Library/CloudStorage, not a volume), or a network mount
(network-disk semantics). FSKit is Apple's native user-space filesystem
framework: kext-less, App-Store-distributable, and mounts with true
local-disk semantics. NetDrive 4.0 already ships it. OpenMount + FSKit
= the only combination of: rclone's 70+ providers, our operational
hardening, AND local-disk appearance with no kext.

## Architecture: FSKit passthrough over the existing engine

```
rclone serve nfs (OpenMount-managed: creds, health, branding, all
                  existing machinery - unchanged)
      |
      v  loopback NFS (kernel client; patient soft mounts)
staging path (e.g. ~/Library/Application Support/OpenMount/staging/<id>)
      |
      v  FSKit extension "openmount" (the new engine layer)
/Volumes/<Drive>  -> appears as a LOCAL DISK
```

The FSKit volume is a PASSTHROUGH: every operation (lookup, stat,
readdir, read, write, create, rename, xattr) maps 1:1 to a Darwin call
on the staging path. This is deliberate - it is the FUSE-T-proven
architecture (NFS loopback + local presentation) but Apple-native, and
it means ALL existing engine behavior (adoption, reclaim, upload drain,
storm fixes) is inherited unchanged. The user-facing volume is local;
the staging NFS mount is an implementation detail.

## Milestone 0 (this change)

A complete FSKit extension built by our script toolchain (no Xcode):

- Sources/OpenMountFS/ - @main UnaryFileSystemExtension entry,
  FSUnaryFileSystem (probe/load/unload of an FSPathURLResource),
  FSVolume with Operations + OpenClose + ReadWrite + Xattr + PathConf,
  FSItem subclass carrying the relative path + a lazy fd.
- Packaging/fskit/ - extension Info.plist (com.apple.fskit.fsmodule
  extension point, personality FSName "openmount") + entitlements.
- scripts/build-fskit.sh - swiftc build of the appex, host app bundle
  (Contents/Extensions/OpenMountFS.appex), ad-hoc codesign with the
  fskit entitlement, lsregister registration.
- Live acceptance: mount -t openmount <src> <dst> presents a local
  directory as a LOCAL volume; ls/cat/dd through the mount round-trips;
  mount(8) shows fskit + local semantics.

## Milestones after 0

1. MountManager integration: engine "fskit" per drive - mount NFS to
   the staging path, then mount -t openmount staging /Volumes/<name>;
   unmount reverses. Finder shows one local volume.
2. Persistence + rename polish, volume icon (.VolumeIcon.icns), Spotlight
   opt-in, capability tuning from real app compatibility reports.
3. macOS 27 migration watch: FSVolume.Handler protocols supersede
   Operations (per the Oct 2026 FSKit update notes) - keep the
   operations layer thin so the migration is mechanical.
4. Signing: the fskit entitlement under Developer ID once enrollment
   completes; App Store distribution becomes possible (FSKit is
   App-Store compatible by design - no competitor on the comparison
   table can say that except via File Provider).

## Risks / open questions

- Entitlement: com.apple.developer.fskit.fsmodule under AD-HOC signing
  (dev) - empirically tested in Milestone 0; production needs Dev ID.
- FSKit extension enablement: System Settings -> Login Items &
  Extensions -> File System Extensions; automating for CI is unknown.
- Performance: double hop (NFS + FSKit userspace) - measured in
  Milestone 0 vs direct NFS; acceptable cost for local-disk semantics.
- FSUnaryFileSystem only (multi-volume FS unsupported by Apple today).
