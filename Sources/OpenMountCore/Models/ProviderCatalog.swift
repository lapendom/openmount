// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Foundation

enum AuthKind: Equatable {
    case oauth
    case credentials
}

/// One credential input in the setup wizard.
struct ProviderField: Identifiable, Equatable {
    enum Kind: Equatable {
        case text
        case secret
        case number
        case path
    }

    /// rclone config key this field feeds.
    let key: String
    let title: String
    let placeholder: String
    let kind: Kind
    let isOptional: Bool
    let defaultValue: String?

    var id: String { key }
}

/// Provider catalog: what OpenMount knows how to connect to in v1.
/// Adding a provider here (plus its fields) is all it takes to make it
/// appear in the wizard.
enum ProviderKind: String, Codable, CaseIterable, Identifiable {
    case googleDrive
    case oneDrive
    case dropbox
    case s3
    case sftp

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .googleDrive: return "Google Drive"
        case .oneDrive: return "OneDrive"
        case .dropbox: return "Dropbox"
        case .s3: return "S3 / S3-compatible"
        case .sftp: return "SFTP"
        }
    }

    /// SF Symbols name for the row and wizard icons.
    var sfSymbol: String {
        switch self {
        case .googleDrive: return "externaldrive.badge.icloud"
        case .oneDrive: return "externaldrive"
        case .dropbox: return "shippingbox"
        case .s3: return "internaldrive"
        case .sftp: return "terminal"
        }
    }

    /// rclone backend type (config section "type" value).
    var rcloneType: String {
        switch self {
        case .googleDrive: return "drive"
        case .oneDrive: return "onedrive"
        case .dropbox: return "dropbox"
        case .s3: return "s3"
        case .sftp: return "sftp"
        }
    }

    var authKind: AuthKind {
        switch self {
        case .s3, .sftp: return .credentials
        default: return .oauth
        }
    }

    var shortDescription: String {
        switch self {
        case .googleDrive: return "Personal and Shared Drives. Sign in with Google."
        case .oneDrive: return "Personal and business OneDrive. Sign in with Microsoft."
        case .dropbox: return "Sign in with Dropbox."
        case .s3: return "AWS S3 and any S3-compatible storage (Wasabi, MinIO, ...)."
        case .sftp: return "SSH file transfer servers. Password, key file, or agent."
        }
    }

    /// Wizard form fields for credential providers. OAuth providers use the
    /// browser flow instead and have no fields.
    var fields: [ProviderField] {
        switch self {
        case .s3:
            return [
                ProviderField(key: "access_key_id", title: "Access Key ID", placeholder: "AKIA...", kind: .text, isOptional: false, defaultValue: nil),
                ProviderField(key: "secret_access_key", title: "Secret Access Key", placeholder: "Secret key", kind: .secret, isOptional: false, defaultValue: nil),
                ProviderField(key: "region", title: "Region", placeholder: "us-east-1", kind: .text, isOptional: true, defaultValue: nil),
                ProviderField(key: "endpoint", title: "Endpoint", placeholder: "https://s3.example.com (S3-compatible only)", kind: .text, isOptional: true, defaultValue: nil),
            ]
        case .sftp:
            return [
                ProviderField(key: "host", title: "Host", placeholder: "ssh.example.com", kind: .text, isOptional: false, defaultValue: nil),
                ProviderField(key: "user", title: "User", placeholder: "username", kind: .text, isOptional: false, defaultValue: nil),
                ProviderField(key: "port", title: "Port", placeholder: "22", kind: .number, isOptional: true, defaultValue: "22"),
                ProviderField(key: "pass", title: "Password", placeholder: "Optional when using keys or ssh-agent", kind: .secret, isOptional: true, defaultValue: nil),
                ProviderField(key: "key_file", title: "Private Key File", placeholder: "~/.ssh/id_ed25519", kind: .path, isOptional: true, defaultValue: nil),
            ]
        case .googleDrive, .oneDrive, .dropbox:
            return []
        }
    }
}
