// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import SwiftUI

/// Shared visual components for the popover, wizard, and settings windows.

struct StatusDot: View {
    let phase: MountPhase
    var connectivity: DriveConnectivity = .unknown

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
    }

    var color: Color {
        if phase.isMountedLike && connectivity == .offline {
            return .orange
        }
        switch phase {
        case .mounted: return .green
        case .mounting, .unmounting: return .orange
        case .unmounted: return Color.secondary.opacity(0.45)
        case .failed: return .red
        }
    }
}

struct ProviderIcon: View {
    let provider: ProviderKind
    var size: CGFloat = 24

    var body: some View {
        Image(systemName: provider.sfSymbol)
            .font(.system(size: size * 0.66, weight: .medium))
            .frame(width: size, height: size)
            .foregroundStyle(.tint)
    }
}

/// Status line shown under a drive name.
struct DriveStatusText: View {
    let runtime: DriveRuntime

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            switch runtime.phase {
            case .mounted:
                HStack(spacing: 4) {
                    Text(UIStrings.mounted)
                    if let backend = runtime.backend {
                        Text(UIStrings.engineTag(backend))
                    }
                    if runtime.isExternal {
                        Text(UIStrings.external)
                    }
                    if let pending = runtime.uploadsPending, pending > 0 {
                        Text(UIStrings.uploadingTag(pending))
                    }
                }
                .font(.caption)
                .foregroundColor(.green)
            case .mounting:
                if let since = runtime.mountingSince {
                    let elapsed = max(0, runtime.mountingElapsedSeconds ?? Int(Date().timeIntervalSince(since)))
                    Label(UIStrings.mountingElapsed(elapsed), systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption).foregroundColor(.orange)
                } else {
                    Label(UIStrings.mounting, systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption).foregroundColor(.orange)
                }
            case .unmounting:
                if let pending = runtime.uploadsPending {
                    Label(UIStrings.waitingForUploads(pending), systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption).foregroundColor(.orange)
                } else {
                    Label(UIStrings.unmounting, systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption).foregroundColor(.orange)
                }
            case .unmounted:
                Text(UIStrings.unmounted)
                    .font(.caption).foregroundColor(.secondary)
            case .failed(let message):
                Text(UIStrings.errorMessage(message))
                    .font(.caption).foregroundColor(.red)
                    .lineLimit(2)
                    .truncationMode(.tail)
            }
            if runtime.phase.isMountedLike, runtime.connectivity == .offline {
                let label: LocalizedStringKey = (runtime.uploadsPending ?? 0) > 0
                    ? UIStrings.offlineUploadsWaiting(runtime.uploadsPending ?? 0)
                    : UIStrings.offline
                Text(label)
                    .font(.caption2)
                    .foregroundColor(.orange)
            }
            if runtime.phase == .mounted, let warning = runtime.lastError {
                Text(warning)
                    .font(.caption2)
                    .foregroundColor(.orange)
                    .lineLimit(2)
                    .truncationMode(.tail)
            }
        }
    }
}

/// Log viewer shown when a drive fails.
struct LogSheet: View {
    let drive: CloudDrive
    let runtime: DriveRuntime
    @ObservedObject var mounts: MountManager
    @Environment(\.dismiss) private var dismiss

    init(drive: CloudDrive, runtime: DriveRuntime, mounts: MountManager) {
        self.drive = drive
        self.runtime = runtime
        self.mounts = mounts
    }

    var body: some View {
        VStack(spacing: 0) {
            Text(UIStrings.rcloneLogTitle(drive.name))
                .font(.headline)
                .padding()
            Divider()
            ScrollView {
                Text(runtime.logTail.joined(separator: "\n"))
                    .font(.system(size: 11, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            Divider()
            HStack {
                Button(UIStrings.copy) {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(runtime.logTail.joined(separator: "\n"), forType: .string)
                }
                Spacer()
                Button(UIStrings.retryMount) {
                    Task { await mounts.mount(drive) }
                    dismiss()
                }
                Button(UIStrings.close) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(minWidth: 480, minHeight: 360)
    }
}

/// The upload queue sheet (issue #10 item 2c): the drive's writeback
/// pending count (from the RC vfs/stats poller) plus per-file retry
/// and failure events parsed from the rclone log. rclone does not
/// expose the per-file pending list over RC, so the log is the
/// per-file source of truth.
struct QueueSheet: View {
    let drive: CloudDrive
    let runtime: DriveRuntime
    @Environment(\.dismiss) private var dismiss

    private var events: [TransferEvent] {
        TransferEventParser.parse(runtime.logTail)
    }

    var body: some View {
        VStack(spacing: 0) {
            Text(UIStrings.uploadQueueTitle(drive.name))
                .font(.headline)
                .padding()
            Divider()
            summary
            Divider()
            ScrollView {
                if events.isEmpty {
                    Text(UIStrings.noQueueEvents)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .center)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(events) { event in
                            QueueEventRow(event: event)
                        }
                    }
                    .padding(.vertical, 8)
                }
            }
            Divider()
            HStack {
                Spacer()
                Button(UIStrings.close) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(minWidth: 480, minHeight: 300)
    }

    /// One line: how many uploads rclone has not finished sending.
    private var summary: some View {
        HStack(spacing: 6) {
            if let pending = runtime.uploadsPending, pending > 0 {
                Text(UIStrings.uploadingCount(pending))
                    .font(.callout.weight(.medium))
                    .foregroundColor(.orange)
                Text(UIStrings.uploadsPendingNote(pending))
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                Text(UIStrings.noUploadsPending)
                    .font(.callout)
                    .foregroundColor(.secondary)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One parsed transfer event: status, file, and failure message. Its
/// own view type keeps the sheet's ForEach content nameable so the
/// probe harness can materialize rows (the ProviderCard pattern).
struct QueueEventRow: View {
    let event: TransferEvent

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(event.statusLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundColor(event.kind == .failed ? .red : .orange)
                Text(event.file)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if !event.message.isEmpty {
                Text(event.message)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 12)
    }
}

/// Selectable provider card for the wizard's first step.
struct ProviderCard: View {
    let provider: ProviderKind
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    ProviderIcon(provider: provider, size: 30)
                    Text(provider.displayName)
                        .font(.body.weight(.semibold))
                }
                Text(provider.shortDescription)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.leading)
                    .frame(minHeight: 32, alignment: .top)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10)
                    .fill(isSelected ? Color.accentColor.opacity(0.15) : Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(isSelected ? Color.accentColor : Color(nsColor: .separatorColor), lineWidth: isSelected ? 2 : 1)
            )
        }
        .buttonStyle(.plain)
    }
}

/// Small labeled control row used in forms.
struct LabeledRow<Content: View>: View {
    let title: String
    let footnote: String?
    @ViewBuilder var content: () -> Content

    init(_ title: String, footnote: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.footnote = footnote
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.callout.weight(.medium))
                Spacer()
                content()
            }
            if let footnote {
                Text(footnote)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, 2)
    }
}
