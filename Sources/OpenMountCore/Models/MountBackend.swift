// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Foundation

/// The mount engine choice for a drive: which strategy OpenMount
/// uses to present the remote as a volume.
enum MountBackend: String, Codable, CaseIterable, Identifiable {
    case auto
    case nfs
    case fuse

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return "Automatic (NFS)"
        case .nfs: return "NFS (kext-less)"
        case .fuse: return "FUSE (FUSE-T / macFUSE)"
        }
    }

    var explanation: String {
        switch self {
        case .auto:
            return "NFS by default. Works on every Mac with no kernel extensions and no extra software."
        case .nfs:
            return "rclone nfsmount: kext-less, unprivileged, no dependencies. Appears as a network volume in Finder."
        case .fuse:
            return "rclone mount over FUSE-T or macFUSE. Appears as a local disk. Requires a FUSE implementation to be installed."
        }
    }

    /// Concrete engine for a mount operation.
    var resolved: ResolvedBackend {
        self == .fuse ? .fuse : .nfs
    }
}

/// The resolved (non-auto) form of a mount backend.
enum ResolvedBackend: String, Codable {
    case nfs
    case fuse

    /// The default engine when the user hasn't chosen one.
    static let `default`: ResolvedBackend = .nfs
}
