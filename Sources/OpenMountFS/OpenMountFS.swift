// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Foundation
import FSKit

/// Entry point of the OpenMount FSKit file system extension.
///
/// The extension presents a path resource (the OpenMount NFS staging
/// mount) as a LOCAL disk volume - kext-less, Apple-native, via FSKit.
@main
struct OpenMountFSExtension: UnaryFileSystemExtension {
    var fileSystem: FSUnaryFileSystem & FSUnaryFileSystemOperations {
        OpenMountFileSystem()
    }
}
