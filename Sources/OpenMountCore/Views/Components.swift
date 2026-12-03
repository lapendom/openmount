import SwiftUI

// Use the property wrapper on SDKs whose Command Line Tools lack SwiftUIMacros.
typealias ViewState<Value> = SwiftUI.State<Value>

/// Shared visual components for the popover, wizard, and settings windows.

struct StatusDot: View {
    let phase: MountPhase

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
    }

    private var color: Color {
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
                    Text("Mounted")
                    if let backend = runtime.backend {
                        Text("· \(backend == .fuse ? "FUSE" : "NFS")")
                    }
                    if runtime.isExternal {
                        Text("· external")
                    }
                }
                .font(.caption)
                .foregroundColor(.green)
            case .mounting:
                Label(runtime.mountProgress.rawValue, systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption).foregroundColor(.orange)
            case .unmounting:
                Label("Unmounting ...", systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption).foregroundColor(.orange)
            case .unmounted:
                Text("Unmounted")
                    .font(.caption).foregroundColor(.secondary)
            case .failed(let message):
                Text("Error: \(message)")
                    .font(.caption).foregroundColor(.red)
                    .lineLimit(2)
                    .truncationMode(.tail)
            }
            if runtime.phase == .mounted, let status = runtime.uploadStatus {
                Label("\(status.queued) waiting · \(status.active) uploading · \(status.errors) cache errors", systemImage: "arrow.up.circle")
                    .font(.caption2)
                    .foregroundColor(status.errors > 0 || status.outOfSpace ? .orange : .secondary)
            }
            if runtime.batchUploadInProgress {
                Text("Uploading missing files…").font(.caption2).foregroundColor(.secondary)
            }
            if runtime.waitingToEject && runtime.phase == .mounted {
                Text("Will eject after uploads finish").font(.caption2).foregroundColor(.orange)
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
    @EnvironmentObject var mounts: MountManager
    @Environment(\.dismiss) private var dismiss

    private var summary: String? {
        if case .failed(let message) = runtime.phase { return message }
        return runtime.lastError
    }

    private var exportedText: String {
        ([summary].compactMap { $0 } + runtime.logTail).joined(separator: "\n")
    }

    var body: some View {
        VStack(spacing: 0) {
            Text("rclone log - \(drive.name)")
                .font(.headline)
                .padding()
            if let summary {
                Text(summary)
                    .font(.callout.weight(.medium))
                    .foregroundColor(.red)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding([.horizontal, .bottom])
            }
            Divider()
            ScrollView {
                Text(runtime.logTail.joined(separator: "\n"))
                    .font(.system(size: 11, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            Divider()
            HStack {
                Button("Copy") {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(exportedText, forType: .string)
                }
                Button("Save Log…") {
                    let panel = NSSavePanel()
                    panel.nameFieldStringValue = "OpenMount-log.txt"
                    if panel.runModal() == .OK, let url = panel.url {
                        do {
                            try exportedText.write(to: url, atomically: true, encoding: .utf8)
                        } catch {
                            NSAlert(error: error).runModal()
                        }
                    }
                }
                Spacer()
                Button("Retry Mount") {
                    Task { await mounts.mount(drive) }
                    dismiss()
                }
                Button("Close") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(minWidth: 480, minHeight: 360)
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
