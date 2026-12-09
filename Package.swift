// swift-tools-version: 5.10
// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors

// OpenMount - open-source macOS menu bar app that mounts cloud storage
// (Google Drive, OneDrive, Dropbox, S3, SFTP) as native /Volumes drives
// using rclone as the backend engine.
//
// Single executable target (everything in one module, matching the direct
// swiftc build in scripts/build.sh); the test target depends on the
// executable and imports it @testable, which SwiftPM has supported since
// tools 5.5.
import PackageDescription

let package = Package(
    name: "OpenMount",
    platforms: [
        .macOS(.v13)
    ],
    targets: [
        .executableTarget(
            name: "OpenMount",
            path: "Sources",
            sources: ["OpenMount", "OpenMountCore"]
        ),
        .testTarget(
            name: "OpenMountTests",
            dependencies: ["OpenMount"],
            path: "Tests/OpenMountTests"
        ),
    ]
)
