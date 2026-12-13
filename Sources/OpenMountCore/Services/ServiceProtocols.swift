// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Foundation
import SwiftUI

// MARK: - Service contracts
//
// These protocols mirror the concrete service surfaces EXACTLY. The
// conformances at the bottom of this file make the mirror
// compile-enforced: change a concrete signature in a way that breaks
// the contract and the build fails. The contract is the stable seam a
// fork or integration builds against.
//
// Why this matters for customization:
// - The default app wires the concrete services (MountManager,
//   ConfigStore, OAuthService, RcloneService) in AppModel. That is
//   the composition root - a fork swaps implementations THERE.
// - Because every requirement below matches the real method the app
//   already calls, a custom implementation (telemetry wrapper,
//   enterprise policy layer, test double) can drop in without
//   touching the views.
// - The class constraint (`: AnyObject`) plus `ObservableObject`
//   refinement means views can adopt the abstraction directly:
//
//       struct DriveRow<Mounts: MountManaging>: View {
//           @ObservedObject var mounts: Mounts
//           var body: some View { /* ... */ }
//       }
//
//   (ProtocolAdoptionTests compiles this exact pattern as a proof.)
//
// Design rules:
// - One protocol per service, surface = what views and the app's
//   composition root actually call (interface segregation).
// - Signatures are copied verbatim from the concrete types, including
//   cross-service parameter types. When a signature legitimately
//   evolves, update the protocol in the same commit - the compiler
//   forces it anyway.
// - No default parameter values in requirements (callers through the
//   abstraction pass every argument); the concrete methods keep their
//   ergonomic defaults.

// MARK: MountManaging - the mount orchestrator surface

@MainActor
protocol MountManaging: ObservableObject, AnyObject {
    var networkOnline: Bool { get }

    func phase(for id: UUID) -> MountPhase
    func runtime(for id: UUID) -> DriveRuntime
    func refreshLogTail(for id: UUID)

    func mount(_ drive: CloudDrive) async
    func unmount(_ drive: CloudDrive, force: Bool, drainDeadline: TimeInterval, preserveMountPoint: Bool) async
    func toggle(_ drive: CloudDrive)
    func ejectAll(drainDeadline: TimeInterval) async
    func skipUploadDrain(for id: UUID)

    func reauthorize(_ drive: CloudDrive, oauth: OAuthService, resolverSession: URLSession) async
    func deleteDrive(_ drive: CloudDrive, force: Bool) async throws

    func openInFinder(_ drive: CloudDrive)
    func openFolderInFinder(_ url: URL)

    func canRefreshFolders(_ drive: CloudDrive) -> Bool
    func refreshFolder(_ folder: URL, on drive: CloudDrive) async throws
    func reportRefreshFailure(_ drive: CloudDrive, _ error: Error)

    func reconcileAtLaunch() async
    /// Startup pass retiring rclone processes orphaned by earlier
    /// sessions (ppid 1, dead mount, no owned handle); fails closed.
    func sweepOrphanedHelpers() async
    func mountDrivesFlaggedForLogin() async
}

// MARK: ConfigStoring - the persisted configuration surface

@MainActor
protocol ConfigStoring: ObservableObject, AnyObject {
    var drives: [CloudDrive] { get }
    var settings: AppSettings { get set }

    func load()
    func acknowledgeLoadFailure()

    func upsert(_ drive: CloudDrive)
    func remove(driveID: UUID)
    func drive(id: UUID) -> CloudDrive?

    func uniqueRemoteName(base: String) -> String
    func uniqueVolumeName(base: String) -> String
    func uniqueCryptRemoteName(remoteName: String) -> String
    func drivesSharingRemote(_ remoteName: String, excluding driveID: UUID) -> [CloudDrive]
    func conflictingDrive(mountPath: String, excluding driveID: UUID) -> CloudDrive?
    func existingAccounts(for provider: ProviderKind) -> [ExistingAccount]
}

// MARK: OAuthManaging - the browser sign-in surface

@MainActor
protocol OAuthManaging: ObservableObject, AnyObject {
    func authorize(provider: ProviderKind, rclone: RcloneService) async throws -> String
    func cancel()
    func clearOrphanedSignIns(binaryPath: String) async
}

// MARK: RcloneManaging - the remote-configuration surface

@MainActor
protocol RcloneManaging: ObservableObject, AnyObject {
    var binaryURL: URL? { get }
    var configURL: URL { get }

    func updateBinary(_ url: URL?) async
    func remoteExists(name: String) async -> Bool
    func configCreate(name: String, type: String, parameters: [String: String], obscure: Bool) async throws
    func configDelete(name: String) async throws
    func configUpdate(name: String, parameters: [String: String]) async throws
    func testConnection(remote: String) async throws
}

// MARK: - Conformances (the compile-enforced mirror)

// The concrete services adopt their contracts. These extensions are
// empty on purpose: the signatures above were copied from these exact
// types, so adoption is purely declarative. If a concrete signature
// drifts from its contract, the compiler fails HERE first.

extension MountManager: MountManaging {}
extension ConfigStore: ConfigStoring {}
extension OAuthService: OAuthManaging {}
extension RcloneService: RcloneManaging {}
