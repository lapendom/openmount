import SwiftUI

/// First-run dependency checker: rclone (required, one-click install via
/// Homebrew or direct download) and FUSE-T (optional - the default NFS
/// engine needs no FUSE at all).
struct OnboardingView: View {
    @EnvironmentObject var dependencies: DependencyManager
    @EnvironmentObject var mounts: MountManager
    @Environment(\.dismiss) private var dismiss

    @ViewState private var rcloneError: String?
    @ViewState private var fuseError: String?
    @ViewState private var rcloneWorking = false
    @ViewState private var fuseWorking = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    rcloneSection
                    fuseSection
                    if dependencies.macFuseState.isOK {
                        macFuseSection
                    }
                }
                .padding(20)
            }
            Divider()
            HStack {
                Spacer()
                if !dependencies.rcloneState.isOK {
                    Button("Skip for now") { dismiss() }
                }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!dependencies.rcloneState.isOK)
                }
            .padding(16)
        }
        .frame(width: 540, height: 430)
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            AppIconView(size: 44)
            VStack(alignment: .leading, spacing: 4) {
                Text("Welcome to OpenMount")
                    .font(.title2.weight(.bold))
                Text("Mount Google Drive, OneDrive, Dropbox, S3, and SFTP as native volumes — powered by rclone, streaming on demand.")
                    .font(.callout)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: rclone

    private var rcloneSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: "terminal")
                        .font(.title3)
                    Text("rclone engine (required)")
                        .font(.callout.weight(.semibold))
                    Spacer()
                    stateBadge(dependencies.rcloneState)
                }

                switch dependencies.rcloneState {
                case .ok(let path, let version):
                    Text("\(version.isEmpty ? "rclone" : "rclone v\(version)") · \(path)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                case .installing(let step):
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(step).font(.caption).foregroundColor(.secondary)
                    }
                case .failed(let message):
                    Label(message, systemImage: "xmark.circle.fill")
                        .foregroundColor(.red)
                        .font(.caption)
                case .missing:
                    Text("rclone powers every mount. OpenMount can install it into its own Application Support folder without modifying your system.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                case .checking:
                    Text("Checking for installed rclone…")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                if let rcloneError {
                    Label(rcloneError, systemImage: "exclamationmark.triangle")
                        .foregroundColor(.orange)
                        .font(.caption)
                }

                if rcloneWorking {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Working…").font(.caption).foregroundColor(.secondary)
                    }
                } else if !dependencies.rcloneState.isOK {
                    HStack(spacing: 12) {
                        Button("Install with Homebrew") {
                            runRcloneInstall { try await dependencies.installRcloneViaHomebrew() }
                        }
                        .disabled(!DependencyManager.isHomebrewInstalled)
                        .help(DependencyManager.isHomebrewInstalled ? "Install rclone via Homebrew" : "Homebrew is not installed on this Mac")
                        Button("Download (no Homebrew needed)") {
                            runRcloneInstall { try await dependencies.installRcloneViaDownload() }
                        }
                    }
                }
            }
        }
    }

    // MARK: FUSE-T

    private var fuseSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: "externaldrive")
                        .font(.title3)
                    Text("FUSE-T (optional)")
                        .font(.callout.weight(.semibold))
                    Spacer()
                    stateBadge(dependencies.fuseTState)
                }
                Text("Optional: OpenMount's default NFS engine needs no FUSE or kernel extensions. Install FUSE-T only if you prefer drives to appear as local disks instead of network volumes.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let fuseError {
                    Label(fuseError, systemImage: "exclamationmark.triangle")
                        .foregroundColor(.orange)
                        .font(.caption)
                }

                if fuseWorking {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Working…").font(.caption).foregroundColor(.secondary)
                    }
                } else if !dependencies.fuseTState.isOK {
                    HStack {
                        Button("Install FUSE-T") {
                            fuseWorking = true
                            fuseError = nil
                            Task {
                                do {
                                    try await dependencies.installFuseT()
                                } catch {
                                    fuseError = error.localizedDescription
                                }
                                fuseWorking = false
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: macFUSE info

    private var macFuseSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: "internaldrive")
                        .font(.title3)
                    Text("macFUSE")
                        .font(.callout.weight(.semibold))
                    Spacer()
                    stateBadge(dependencies.macFuseState)
                }
                if dependencies.macFuseState.isOK {
                    Text("Detected. OpenMount will use it only when a drive is set to the FUSE engine.")
                        .font(.caption).foregroundColor(.secondary)
                } else {
                    Text("Not installed. Installing macFUSE requires lowering system security (Recovery Mode) on Apple Silicon; OpenMount never does that for you. Use the NFS engine or FUSE-T instead.")
                        .font(.caption).foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func stateBadge(_ state: DependencyManager.State) -> some View {
        HStack(spacing: 4) {
            switch state {
            case .ok:
                Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                Text("Ready").font(.caption).foregroundColor(.green)
            case .missing:
                Image(systemName: "circle.dashed").foregroundColor(.secondary)
                Text("Not installed").font(.caption).foregroundColor(.secondary)
            case .installing:
                ProgressView().controlSize(.mini)
            case .failed:
                Image(systemName: "xmark.circle.fill").foregroundColor(.red)
            case .checking:
                ProgressView().controlSize(.mini)
            }
        }
    }

    private func runRcloneInstall(_ operation: @escaping () async throws -> Void) {
        rcloneWorking = true
        rcloneError = nil
        Task {
            do {
                try await operation()
            } catch {
                rcloneError = error.localizedDescription
            }
            rcloneWorking = false
        }
    }
}
