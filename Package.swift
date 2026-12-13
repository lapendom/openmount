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
        // The FinderSync appex source, as its own target so the test
        // target can import it and CI's swift test exercises the
        // runtime wiring (principal-class lookup, menu, notification
        // hop). The app executable never contains it; the shipped
        // appex binary is built by scripts/build-findersync.sh.
        .target(
            name: "OpenMountFinderSync",
            path: "Sources/OpenMountFinderSync"
        ),
        .testTarget(
            name: "OpenMountTests",
            dependencies: ["OpenMount", "OpenMountFinderSync"],
            path: "Tests/OpenMountTests"
        ),
    ]
)
