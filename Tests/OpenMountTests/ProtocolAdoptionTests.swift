// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import SwiftUI
import Testing
import Foundation
#if canImport(OpenMount)
@testable import OpenMount
#endif

/// Proves the ServiceProtocols contracts are usable, not decorative:
/// a view generic over the abstraction, existential references, and
/// the concrete services flowing through both. If the contract stops
/// working against real instances, this suite fails first. The recipe
/// is the one FORKING.md documents for forks.
@MainActor
struct ProtocolAdoptionTests {

    /// The documented adoption pattern: a view generic over the
    /// service protocol (compiles because MountManaging refines
    /// ObservableObject and is class-constrained).
    private struct NetworkRow<Mounts: MountManaging>: View {
        @ObservedObject var mounts: Mounts

        var body: some View {
            Text(mounts.networkOnline ? "network online" : "network offline")
        }
    }

    private func makeManager(
        _ fx: Fixtures
    ) -> (manager: MountManager, store: ConfigStore, rclone: RcloneService) {
        let binaries = fx.fakeBinaries([:])
        let rclone = RcloneService(
            configURL: fx.root.appendingPathComponent("rclone.conf"),
            binaries: binaries
        )
        let deps = DependencyManager(
            directory: fx.root, binaries: binaries, session: StubbedSession.make())
        let store = ConfigStore(directory: fx.root)
        let manager = MountManager(store: store, rclone: rclone, dependencies: deps)
        return (manager, store, rclone)
    }

    @Test func genericViewCompilesAndRendersOverTheConcreteManager() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let (manager, _, _) = makeManager(fx)

        // The generic view accepts the concrete service as its type
        // argument and its body renders - exactly what a fork's custom
        // view does, proven end-to-end through the ViewProbe harness.
        let row = NetworkRow(mounts: manager)
        #expect(ViewProbe.findAll(row.body, of: Text.self).count == 1)
    }

    @Test func existentialDispatchMatchesConcreteBehavior() {
        let fx = Fixtures()
        defer { fx.cleanup() }
        let (manager, store, rclone) = makeManager(fx)

        // MountManaging existential: dispatch through the abstraction
        // returns what the concrete instance returns.
        let abstract: any MountManaging = manager
        let id = UUID()
        #expect(abstract.phase(for: id) == manager.phase(for: id))
        #expect(abstract.networkOnline == manager.networkOnline)

        // ConfigStoring existential: mutations land in the same store
        // the concrete references hold.
        let config: any ConfigStoring = store
        config.upsert(CloudDrive(
            name: "Proto", remoteName: "omremote",
            provider: .googleDrive, mountPath: "/tmp/proto-drive"))
        #expect(config.drives.count == 1)
        #expect(config.drives[0].name == "Proto")
        #expect(config.drive(id: config.drives[0].id)?.remoteName == "omremote")

        // RcloneManaging existential: the configuration surface reads
        // through the abstraction.
        let rc: any RcloneManaging = rclone
        #expect(rc.configURL.lastPathComponent == "rclone.conf")
    }
}
