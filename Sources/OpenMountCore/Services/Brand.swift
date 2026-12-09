// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Foundation

/// The single branding configuration. Every user-visible string, every
/// system identifier, and every product default lives here, so a fork
/// can rebrand by changing this one file and rebuilding. Runtime
/// strings, mount identities, tunable defaults, and (via
/// `scripts/brand.py` at build time) the app bundle's name and
/// identifiers all follow. See FORKING.md for the complete fork
/// checklist.
///
/// The defaults below are the OpenMount identity (MIT licensed, free
/// forever). A fork may change these values and ship its own product,
/// subject to the MIT license terms (the original copyright notice
/// must be retained in the fork's distribution).
///
/// This file is machine-parsed by `scripts/brand.py`, which reads the
/// `static let <name> = <literal>` declarations to stamp Info.plist at
/// build time. Keep string constants in that exact one-line format.
enum Brand {
    // MARK: - Identity

    /// The app name shown in Finder, the menu bar, window titles,
    /// About panels, and all user-facing text.
    static let appName = "OpenMount"

    /// The macOS bundle identifier (reverse-DNS), stamped into the
    /// app bundle's Info.plist at build time by scripts/brand.py.
    static let bundleIdentifier = "org.openmount.app"

    /// One-line description shown in Settings > About.
    static let tagline = "Mounts Google Drive, OneDrive, Dropbox, S3 and SFTP as native /Volumes drives via rclone"

    /// Copyright line shown in Settings > About. MIT requires keeping
    /// the original copyright notice in derived distributions.
    static let copyright = "Copyright (c) 2026 OpenMount contributors"

    /// License name shown in Settings > About.
    static let license = "MIT"

    /// The source repository linked from Settings > About.
    static let repositoryURL = "https://github.com/sulthonzh/openmount"

    // MARK: - Filesystem identity

    /// The NFS server name in mount specs (visible in Finder's Get
    /// Info) and the /etc/hosts alias used for branded mounts.
    static let nfsServerName = "OpenMount"

    /// The directory name under ~/Library/Application Support/ where
    /// config, logs, and per-drive caches live.
    static let supportDirectoryName = "OpenMount"

    /// The os_log subsystem (visible in Console.app).
    static let logSubsystem = "org.openmount.app"

    // MARK: - Integrations

    /// The rclone download server (for the managed binary installer).
    static let rcloneDownloadURL = "https://downloads.rclone.org"

    // MARK: - Product defaults (a fork can tune the product feel)

    /// Default VFS cache size cap (GB per drive).
    static let defaultCacheMaxSizeGB = 5

    /// Default VFS cache max age (hours).
    static let defaultCacheMaxAgeHours = 24

    /// Default directory cache time (minutes).
    static let defaultDirCacheTimeMinutes = 30

    /// Default read chunk size (MB) - small for smooth browsing.
    static let defaultReadChunkSizeMB = 1

    /// Default per-open-file memory buffer (MB) - bounded for Finder
    /// thumbnail fan-out.
    static let defaultBufferSizeMB = 2

    /// NFS soft-mount timeout (seconds; mount_nfs timeo is tenths).
    static let defaultNFSTimeoutSeconds = 60

    /// NFS soft-mount retransmit count.
    static let defaultNFSRetrans = 2

    /// VFS write-back delay (seconds).
    static let defaultWriteBackSeconds = 5

    /// Upload drain deadline for interactive unmount (seconds).
    static let defaultDrainDeadlineSeconds = 60

    /// Upload drain deadline for quit-path unmount (seconds).
    static let quitDrainDeadlineSeconds = 10
    /// Maximum seconds to wait for the volume to appear after starting
    /// rclone. 180 (not the old 30): a writeback-queue recovery after an
    /// interrupted session can take 40+ seconds before the volume even
    /// starts appearing, and the old 30-second ceiling killed healthy
    /// recoveries mid-flight (issue #10 item 1).
    static let defaultMountWaitSeconds = 180
}
