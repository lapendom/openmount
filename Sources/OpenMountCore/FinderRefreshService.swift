import AppKit

/// Receives Finder's selection through the macOS Services menu.
@MainActor
final class FinderRefreshService: NSObject {
    private let mounts: MountManager
    private let startup: Task<Void, Never>

    init(mounts: MountManager, startup: Task<Void, Never>) {
        self.mounts = mounts
        self.startup = startup
    }

    @objc(refreshFinderSelection:userData:error:)
    func refreshFinderSelection(
        _ pasteboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>?
    ) {
        let items = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] ?? []
        guard !items.isEmpty else {
            error?.pointee = "Select a file or folder in Finder." as NSString
            return
        }

        // Finder can continue browsing while rclone refreshes the selection.
        Task {
            await startup.value
            do {
                try await mounts.refreshFinderSelection(items)
            } catch {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Could Not Refresh Folder"
                alert.informativeText = error.localizedDescription
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            }
        }
    }
}
