// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Testing
import Foundation
import ServiceManagement

#if canImport(OpenMount)
@testable import OpenMount
#endif

/// LoginItemManager's state machine driven by a configurable fake:
/// every SMAppService status maps to the right enabled flag and
/// description, and register/unregister failures refresh state before
/// rethrowing.
private final class FakeLoginItemService: LoginItemManaging {
    var status: SMAppService.Status = .notRegistered
    var registerError: Error?
    var unregisterError: Error?
    private(set) var registerCalls = 0
    private(set) var unregisterCalls = 0

    func currentStatus() -> SMAppService.Status { status }

    func register() async throws {
        registerCalls += 1
        if let registerError { throw registerError }
        status = .enabled
    }

    func unregister() async throws {
        unregisterCalls += 1
        if let unregisterError { throw unregisterError }
        status = .notRegistered
    }
}

@MainActor
@Suite
struct LoginItemManagerTests {

    @Test func refreshMapsEverySystemStatus() {
        let fake = FakeLoginItemService()
        let manager = LoginItemManager(service: fake)

        fake.status = .enabled
        manager.refresh()
        #expect(manager.enabled)
        #expect(manager.statusDescription == "Active - OpenMount starts at login")

        fake.status = .requiresApproval
        manager.refresh()
        #expect(!manager.enabled)
        #expect(manager.statusDescription.contains("Needs approval"))
        #expect(manager.statusDescription.contains("Login Items"))

        fake.status = .notRegistered
        manager.refresh()
        #expect(!manager.enabled)
        #expect(manager.statusDescription == "Off")

        fake.status = .notFound
        manager.refresh()
        #expect(!manager.enabled)
        #expect(manager.statusDescription.contains("Run the installed app"))
    }

    @Test func setEnabledTrueRegistersAndRefreshes() async throws {
        let fake = FakeLoginItemService()
        let manager = LoginItemManager(service: fake)

        try await manager.setEnabled(true)

        #expect(fake.registerCalls == 1)
        #expect(fake.unregisterCalls == 0)
        #expect(manager.enabled)
        #expect(manager.statusDescription == "Active - OpenMount starts at login")
    }

    @Test func setEnabledFalseUnregistersAndRefreshes() async throws {
        let fake = FakeLoginItemService()
        fake.status = .enabled
        let manager = LoginItemManager(service: fake)
        manager.refresh()
        #expect(manager.enabled)

        try await manager.setEnabled(false)

        #expect(fake.unregisterCalls == 1)
        #expect(fake.registerCalls == 0)
        #expect(!manager.enabled)
        #expect(manager.statusDescription == "Off")
    }

    @Test func defaultServiceReadsTheRealSystemStatus() {
        // The default service is the real SMAppService wrapper. Reading
        // the status is side-effect free; register/unregister are never
        // exercised in tests (they would mutate real login items).
        let manager = LoginItemManager()
        manager.refresh()
        // Whatever the machine reports, the published state must be
        // consistent with it.
        #expect(manager.enabled == (manager.statusDescription.hasPrefix("Active")))
        #expect(!manager.statusDescription.isEmpty)
    }

    @Test func setEnabledFailureRefreshesThenRethrows() async throws {
        let fake = FakeLoginItemService()
        fake.registerError = URLError(.badURL)
        let manager = LoginItemManager(service: fake)

        do {
            try await manager.setEnabled(true)
            Issue.record("expected the register failure to surface")
        } catch {
            #expect(error is URLError)
        }
        #expect(fake.registerCalls == 1)
        // The failure path refreshed before rethrowing: state matches the
        // fake's current status, not a stale value.
        #expect(!manager.enabled)
        #expect(manager.statusDescription == "Off")

        // The unregister failure path behaves the same way.
        fake.registerError = nil
        fake.unregisterError = URLError(.badURL)
        try await manager.setEnabled(true) // now the fake reports enabled
        #expect(manager.enabled)
        do {
            try await manager.setEnabled(false)
            Issue.record("expected the unregister failure to surface")
        } catch {
            #expect(error is URLError)
        }
        #expect(fake.unregisterCalls == 1)
        #expect(manager.enabled)
        #expect(manager.statusDescription == "Active - OpenMount starts at login")
    }
}
