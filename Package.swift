// swift-tools-version: 5.10
// OpenMount - open-source macOS menu bar app that mounts cloud storage
// (Google Drive, OneDrive, Dropbox, S3, SFTP) as native /Volumes drives
// using rclone as the backend engine.
import PackageDescription

let package = Package(
    name: "OpenMount",
    platforms: [
        .macOS(.v13)
    ],
    targets: [
        // Core library: models, persistence, services, SwiftUI views.
        // Kept separate from the executable so tests can import it and
        // so the app entry point stays a single thin file.
        .target(
            name: "OpenMountCore",
            path: "Sources/OpenMountCore"
        ),
        .executableTarget(
            name: "OpenMount",
            dependencies: ["OpenMountCore"],
            path: "Sources/OpenMount"
        ),
        .testTarget(
            name: "OpenMountTests",
            dependencies: ["OpenMountCore"],
            path: "Tests/OpenMountTests"
        ),
    ]
)
