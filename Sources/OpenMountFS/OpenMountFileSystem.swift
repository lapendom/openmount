// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Foundation
import FSKit
import os

/// The OpenMount file system module: recognizes a path resource (the
/// per-drive NFS staging mount) and instantiates the passthrough volume
/// on top of it.
final class OpenMountFileSystem: FSUnaryFileSystem, FSUnaryFileSystemOperations {
    private let logger = Logger(subsystem: "org.openmount.app", category: "fskit")

    func probeResource(
        resource: FSResource,
        replyHandler: @escaping (FSProbeResult?, (any Error)?) -> Void
    ) {
        // Every existing directory is a usable OpenMount resource: the
        // staging path is created and NFS-mounted by the OpenMount app
        // before it invokes mount(8).
        guard let path = resourcePath(resource) else {
            replyHandler(nil, fs_errorForPOSIXError(POSIXError.ENOENT.rawValue))
            return
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir),
              isDir.boolValue else {
            replyHandler(nil, fs_errorForPOSIXError(POSIXError.ENOENT.rawValue))
            return
        }
        logger.info("probeResource accepted staging path \(path, privacy: .public)")
        replyHandler(
            FSProbeResult.usable(
                name: "OpenMount",
                containerID: FSContainerIdentifier(uuid: OMFSConstants.containerIdentifier)
            ),
            nil
        )
    }

    func loadResource(
        resource: FSResource,
        options: FSTaskOptions,
        replyHandler: @escaping (FSVolume?, (any Error)?) -> Void
    ) {
        containerStatus = .ready
        guard let path = resourcePath(resource) else {
            replyHandler(nil, fs_errorForPOSIXError(POSIXError.ENOENT.rawValue))
            return
        }
        logger.info("loadResource staging \(path, privacy: .public)")
        replyHandler(OpenMountVolume(sourceRoot: path), nil)
    }

    func unloadResource(
        resource: FSResource,
        options: FSTaskOptions,
        replyHandler reply: @escaping ((any Error)?) -> Void
    ) {
        logger.info("unloadResource")
        reply(nil)
    }

    func didFinishLoading() {
        logger.info("OpenMount FSKit module loaded")
    }

    /// The filesystem path of an FSPathURLResource.
    private func resourcePath(_ resource: FSResource) -> String? {
        guard let urlResource = resource as? FSPathURLResource else { return nil }
        return urlResource.url.path
    }
}

enum OMFSConstants {
    static let containerIdentifier = UUID(uuidString: "4F4D4F55-4E54-4D54-4653-4B4954436F72")!
}
