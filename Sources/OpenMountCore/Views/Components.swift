import SwiftUI
import AppKit

// Use the property wrapper on SDKs whose Command Line Tools lack SwiftUIMacros.
typealias ViewState<Value> = SwiftUI.State<Value>

/// Shared visual components for the popover, wizard, and settings windows.

struct AppIconView: View {
    var size: CGFloat = 32

    var body: some View {
        if let image = Self.bundledIcon {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        } else {
            Image(systemName: "externaldrive.fill")
                .font(.system(size: size * 0.52, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: size, height: size)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: size * 0.26))
                .accessibilityHidden(true)
        }
    }

    private static let bundledIcon: NSImage? = {
        if let url = Bundle.main.url(forResource: "OpenMount", withExtension: "icns"),
           let image = NSImage(contentsOfFile: url.path), image.isValid {
            return image
        }
        return nil
    }()
}

/// Translucent Liquid Glass style header glyph matching macOS menu bar popovers.
struct TransparentAppIconView: View {
    var size: CGFloat = 34

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color.primary.opacity(0.13), Color.primary.opacity(0.05)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.75)
                )
            Canvas { ctx, sz in
                let s = min(sz.width, sz.height)
                let pad = s * 0.16
                let w = s - pad * 2
                let ox = pad
                let oy = pad

                func mapX(_ gx: CGFloat) -> CGFloat { ox + (gx - 232) / 560.0 * w }
                func mapY(_ gy: CGFloat) -> CGFloat { oy + (gy - 222) / 560.0 * w }
                func mapR(_ gr: CGFloat) -> CGFloat { gr / 560.0 * w }

                var cloud = Path()
                cloud.addRect(CGRect(x: mapX(362), y: mapY(400), width: mapR(300), height: mapR(92)))
                cloud.addEllipse(in: CGRect(x: mapX(362 - 78), y: mapY(414 - 78), width: mapR(156), height: mapR(156)))
                cloud.addEllipse(in: CGRect(x: mapX(486 - 122), y: mapY(356 - 122), width: mapR(244), height: mapR(244)))
                cloud.addEllipse(in: CGRect(x: mapX(598 - 92), y: mapY(384 - 92), width: mapR(184), height: mapR(184)))
                cloud.addEllipse(in: CGRect(x: mapX(662 - 78), y: mapY(414 - 78), width: mapR(156), height: mapR(156)))
                ctx.fill(cloud, with: .foreground)

                let driveRect = CGRect(x: mapX(262), y: mapY(568), width: mapR(500), height: mapR(186))
                ctx.fill(RoundedRectangle(cornerRadius: mapR(56), style: .continuous).path(in: driveRect), with: .foreground)

                ctx.blendMode = .destinationOut
                let bayRect = CGRect(x: mapX(322), y: mapY(624), width: mapR(380), height: mapR(74))
                ctx.fill(RoundedRectangle(cornerRadius: mapR(37), style: .continuous).path(in: bayRect), with: .color(.black))

                ctx.blendMode = .normal
                let ledRect = CGRect(x: mapX(660 - 20), y: mapY(661 - 20), width: mapR(40), height: mapR(40))
                ctx.fill(Path(ellipseIn: ledRect), with: .foreground)
            }
            .compositingGroup()
            .foregroundStyle(.primary.opacity(0.90))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct SheetHeader: View {
    let title: String
    let subtitle: String
    let systemImage: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 36, height: 36)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .help(subtitle)
            }
            Spacer(minLength: 0)
        }
    }
}

struct StatusDot: View {
    let phase: MountPhase

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
    }

    private var color: Color {
        switch phase {
        case .mounted: return Color(nsColor: .systemGreen)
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
    var onDismissWarning: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            switch runtime.phase {
            case .mounted:
                if runtime.waitingToEject {
                    Label("Waiting to eject…", systemImage: "clock")
                        .accessibilityLabel("Mounted. Waiting to eject.")
                } else {
                    HStack(spacing: 5) {
                        StatusDot(phase: .mounted)
                            .accessibilityHidden(true)
                        Text("Mounted")
                        if let backend = runtime.backend {
                            Text("· \(backend == .fuse ? "FUSE" : "NFS")")
                        }
                    }
                }
            case .mounting:
                Text(runtime.mountProgress.rawValue)
            case .unmounting:
                Text("Ejecting…")
            case .unmounted:
                Text("Unmounted")
            case .failed(let message):
                warning("Mount failed: \(message)", tint: .red)
            }
            if runtime.batchUploadInProgress {
                Text("Uploading missing files…")
            }
            if runtime.phase == .mounted, let warning = runtime.lastError {
                HStack(alignment: .top, spacing: 4) {
                    self.warning(warning, tint: .orange)
                    if let onDismissWarning {
                        Button {
                            onDismissWarning()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 16, height: 16)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Dismiss warning")
                        .accessibilityLabel("Dismiss warning")
                    }
                }
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func warning(_ message: String, tint: Color) -> some View {
        Label {
            Text(message).foregroundStyle(.primary)
        } icon: {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(tint)
                .accessibilityHidden(true)
        }
        .lineLimit(2)
        .help(message)
    }
}

/// Log viewer shown when a drive fails or has diagnostics.
struct LogSheet: View {
    let drive: CloudDrive
    let runtime: DriveRuntime
    @EnvironmentObject var mounts: MountManager
    @Environment(\.dismiss) private var dismiss

    private var summary: String? {
        if case .failed(let message) = runtime.phase { return message }
        return runtime.lastError
    }

    private var logLines: [String] {
        mounts.logLines(for: drive.id)
    }

    private var exportedText: String {
        ([summary].compactMap { $0 } + logLines).joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(
                title: "rclone Log",
                subtitle: drive.name,
                systemImage: "doc.text.magnifyingglass"
            )
            .padding(18)
            if let summary {
                Label(summary, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                    .padding(.horizontal, 18)
                    .padding(.bottom, 12)
            }
            Divider()
            ScrollView {
                if logLines.isEmpty {
                    Text("No log lines recorded for this session.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                } else {
                    Text(logLines.joined(separator: "\n"))
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
            }
            Divider()
            HStack {
                Button("Copy") {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.setString(exportedText, forType: .string)
                }
                .disabled(exportedText.isEmpty)
                Button("Save Log…") {
                    let panel = NSSavePanel()
                    panel.nameFieldStringValue = "OpenMount-\(RemoteNameSanitizer.sanitize(drive.name))-log.txt"
                    if panel.runModal() == .OK, let url = panel.url {
                        do {
                            try exportedText.write(to: url, atomically: true, encoding: .utf8)
                        } catch {
                            NSAlert(error: error).runModal()
                        }
                    }
                }
                .disabled(exportedText.isEmpty)
                Spacer()
                if runtime.phase != .mounted && !runtime.phase.isBusy {
                    Button("Retry Mount") {
                        Task { await mounts.mount(drive) }
                        dismiss()
                    }
                }
                Button("Close") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(width: 520, height: 380)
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
