import Foundation
import ServiceManagement

/// Launch-at-login via SMAppService (macOS 13+). Per-drive auto-mount is
/// handled at app launch (mountDrivesFlaggedForLogin), so the login item
/// only needs to start the app.
@MainActor
final class LoginItemManager: ObservableObject {
    @Published private(set) var enabled = false
    @Published private(set) var statusDescription = "Off"

    func refresh() {
        let status = SMAppService.mainApp.status
        enabled = status == .enabled
        statusDescription = Self.describe(status)
    }

    func setEnabled(_ on: Bool) async throws {
        do {
            if on {
                try await SMAppService.mainApp.register()
            } else {
                try await SMAppService.mainApp.unregister()
            }
        } catch {
            refresh()
            throw error
        }
        refresh()
    }

    private static func describe(_ status: SMAppService.Status) -> String {
        switch status {
        case .enabled:
            return "Active - OpenMount starts at login"
        case .requiresApproval:
            return "Needs approval - open System Settings > Login Items to allow OpenMount"
        case .notRegistered:
            return "Off"
        case .notFound:
            return "Run the installed app (not swift run) to enable"
        @unknown default:
            return "Unknown"
        }
    }
}
