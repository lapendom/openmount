// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Foundation

/// Absolute paths of the system binaries OpenMount shells out to. The
/// defaults are the real system paths; tests inject a table pointing at
/// scripted fakes so no test can reach the real diskutil, mount table,
/// or /Volumes. Per-instance injection (never a global) because Swift
/// Testing runs suites in parallel.
struct SystemBinaries: Equatable {
    var diskutil: String
    var umount: String
    var mount: String
    /// The NFS mount helper OpenMount invokes itself (the branded
    /// server-name mount spec). rclone's integrated nfsmount hardcodes
    /// "localhost" in the spec; by mounting ourselves we control it.
    var mountNfs: String
    var pgrep: String
    var ps: String
    var xattr: String
    var unzip: String
    var osascript: String
    /// Where locateBrew() searches for a Homebrew to drive installs.
    /// A list because GUI apps cannot rely on PATH.
    var brewSearchPaths: [String]
    /// Well-known rclone locations probed when the user has not chosen a
    /// binary (homebrew first, then the Intel-era default).
    var rcloneSearchPaths: [String]
    /// PATH scanned as a last resort for rclone. A string (not a list) so
    /// tests can pin it to empty for hermetic .missing runs.
    var environmentPath: String
    /// FUSE-T presence probe paths (injectable so tests render both
    /// branches without the real kexts installed).
    var fuseTSearchPaths: [String]
    /// macFUSE presence probe paths.
    var macFUSEPaths: [String]

    /// The real system paths.
    static let live = SystemBinaries(
        diskutil: "/usr/sbin/diskutil",
        umount: "/sbin/umount",
        mount: "/sbin/mount",
        mountNfs: "/sbin/mount_nfs",
        pgrep: "/usr/bin/pgrep",
        ps: "/bin/ps",
        xattr: "/usr/bin/xattr",
        unzip: "/usr/bin/unzip",
        osascript: "/usr/bin/osascript",
        brewSearchPaths: ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"],
        rcloneSearchPaths: ["/opt/homebrew/bin/rclone", "/usr/local/bin/rclone"],
        environmentPath: ProcessInfo.processInfo.environment["PATH"] ?? "",
        fuseTSearchPaths: [
            "/usr/local/lib/libfuse-t.dylib",
            "/usr/local/lib/libfuse-t.2.dylib",
            "/usr/local/bin/fuse-t",
        ],
        macFUSEPaths: [
            "/Library/Filesystems/macfuse.fs",
            "/usr/local/lib/libfuse.2.dylib",
        ]
    )
}
