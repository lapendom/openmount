// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Foundation
import FSKit

/// A passthrough FSKit item: a node in the presented volume that maps
/// 1:1 to a path under the staging root. The file identifier is a
/// stable hash of the relative path (consistent across lookups and
/// readdir within a mount); file descriptors open lazily on first I/O.
final class OMFSItem: FSItem {
    let relativePath: String
    let name: FSFileName
    let itemID: FSItem.Identifier

    /// Lazily opened descriptor for read/write passthrough.
    var fileDescriptor: Int32 = -1

    init(relativePath: String, name: FSFileName) {
        self.relativePath = relativePath
        self.name = name
        if relativePath.isEmpty {
            self.itemID = .rootDirectory
        } else {
            self.itemID = FSItem.Identifier(rawValue: OMFSItem.pathHash(relativePath)) ?? .invalid
        }
    }

    /// FNV-1a over the relative path: stable, cheap, 64-bit.
    static func pathHash(_ path: String) -> UInt64 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in path.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return hash == FSItem.Identifier.rootDirectory.rawValue
            ? hash &+ 1  // never collide with the root sentinel
            : hash
    }
}
