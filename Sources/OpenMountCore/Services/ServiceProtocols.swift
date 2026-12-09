import Foundation
import SwiftUI

// MARK: - Service protocols
//
// These protocols define the surface that views depend on. Concrete
// services implement them. Tests inject fakes. Third-party builds
// inject their own implementations. This is the dependency inversion
// that makes every view customizable: swap the protocol implementation,
// the view doesn't change.
//
// Design rules:
// - Each protocol is the MINIMUM surface views actually use (interface
//   segregation — no kitchen-sink protocols)
// - @MainActor on protocols that touch UI-observable state
// - Views receive protocols, never concrete types

// MARK: MountManaging — what views need from the mount orchestrator

@MainActor
protocol MountManaging: ObservableObject {
    var networkOnline: Bool { get }
    var store: ConfigStoring { get }

    func phase(for id: UUID) -> MountPhase
    func runtime(for id: UUID) -> DriveRuntime
    func mount(_ drive: CloudDrive) async
    func unmount(_ drive: CloudDrive, force: Bool, preserveMountPoint: Bool) async
    func deleteDrive(_ drive: CloudDrive, force: Bool) async throws
    func ejectAll() async
    func reauthorize(_ drive: CloudDrive, oauth: OAuthManaging, resolverSession: URLSession) async
    func canRefreshFolders(_ drive: CloudDrive) -> Bool
    func refreshFolder(_ folder: URL, on drive: CloudDrive) async throws
    func reportRefreshFailure(_ drive: CloudDrive, _ error: Error)
    func openInFinder(_ drive: CloudDrive)
    func openFolderInFinder(_ url: URL)
}

// MARK: ConfigStoring — what views need from the config store

@MainActor
protocol ConfigStoring: ObservableObject {
    var drives: [CloudDrive] { get }
    var settings: AppSettings { get set }

    func upsert(_ drive: CloudDrive)
    func conflictingDrive(mountPath: String, excluding: UUID) -> CloudDrive?
    func existingAccounts(for provider: ProviderKind) -> [CloudDrive]
    func drivesSharingRemote(_ remoteName: String) -> [CloudDrive]
    func uniqueRemoteName(for provider: ProviderKind) -> String
    func uniqueVolumeName(for name: String) -> String
    func uniqueCryptRemoteName(base: String) -> String
}

// MARK: OAuthManaging — what views need from the OAuth service

@MainActor
protocol OAuthManaging: ObservableObject {
    func authorize(provider: ProviderKind, rclone: RcloneManaging) async throws -> String
    func cancel()
}

// MARK: RcloneManaging — what views need from the rclone service

@MainActor
protocol RcloneManaging: ObservableObject {
    var binaryURL: URL? { get }
    var configURL: URL { get }

    func remoteExists(name: String) async -> Bool
    func configCreate(name: String, type: String, parameters: [String: String], obscure: Bool) async throws
    func configDelete(name: String) async throws
    func testConnection(name: String) async throws
    func obscure(_ value: String) async throws -> String
}
