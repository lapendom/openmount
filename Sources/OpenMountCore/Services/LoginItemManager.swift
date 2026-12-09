// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Foundation
import ServiceManagement

/// Launch-at-login via SMAppService (macOS 13+). Per-drive auto-mount is
/// handled at app launch (mountDrivesFlaggedForLogin), so the login item
/// only needs to start the app.
///
/// The system service is wrapped in a protocol so tests can drive the
/// state machine without registering a real login item.
@MainActor
final class LoginItemManager: ObservableObject {
    @Published private(set) var enabled = false
    @Published private(set) var statusDescription = "Off"

    private let service: LoginItemManaging

    init(service: LoginItemManaging = SystemLoginItemService()) {
        self.service = service
    }

    func refresh() {
        let status = service.currentStatus()
        enabled = status == .enabled
        statusDescription = Self.describe(status)
    }

    func setEnabled(_ on: Bool) async throws {
        do {
            if on {
                try await service.register()
            } else {
                try await service.unregister()
            }
        } catch {
            refresh()
            throw error
        }
        refresh()
    }

    static func describe(_ status: SMAppService.Status) -> String {
        switch status {
        case .enabled:
            return "Active - \(Brand.appName) starts at login"
        case .requiresApproval:
            return "Needs approval - open System Settings > Login Items to allow \(Brand.appName)"
        case .notRegistered:
            return "Off"
        case .notFound:
            return "Run the installed app (not swift run) to enable"
        @unknown default:
            return "Unknown"
        }
    }
}

/// System boundary: register/unregister the app's login item. Fakes are
/// injected by tests (LoginItemManaging).
protocol LoginItemManaging {
    func currentStatus() -> SMAppService.Status
    func register() async throws
    func unregister() async throws
}

/// The real SMAppService-backed implementation.
struct SystemLoginItemService: LoginItemManaging {
    func currentStatus() -> SMAppService.Status {
        SMAppService.mainApp.status
    }

    func register() async throws {
        try await SMAppService.mainApp.register()
    }

    func unregister() async throws {
        try await SMAppService.mainApp.unregister()
    }
}
