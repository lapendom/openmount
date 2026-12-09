// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Testing
import Foundation
#if canImport(OpenMount)
@testable import OpenMount
#endif

/// The provider catalog: display metadata, rclone backend types, auth
/// kinds, and wizard form fields for every provider OpenMount v1 offers.
@Suite
struct ProviderCatalogMoreTests {

    // MARK: Identity and display metadata

    @Test(arguments: [
        (ProviderKind.googleDrive, "Google Drive", "externaldrive.badge.icloud", "drive", AuthKind.oauth),
        (ProviderKind.oneDrive, "OneDrive", "externaldrive", "onedrive", AuthKind.oauth),
        (ProviderKind.dropbox, "Dropbox", "shippingbox", "dropbox", AuthKind.oauth),
        (ProviderKind.s3, "S3 / S3-compatible", "internaldrive", "s3", AuthKind.credentials),
        (ProviderKind.sftp, "SFTP", "terminal", "sftp", AuthKind.credentials),
    ])
    func providerMetadata(provider: ProviderKind, name: String, symbol: String, rcloneType: String, auth: AuthKind) {
        #expect(provider.displayName == name)
        #expect(provider.sfSymbol == symbol)
        #expect(provider.rcloneType == rcloneType)
        #expect(provider.authKind == auth)
    }

    /// The catalog exposes exactly the five v1 providers, each identified
    /// by its own raw value.
    @Test func catalogListsExactlyTheFiveProviders() {
        #expect(ProviderKind.allCases == [.googleDrive, .oneDrive, .dropbox, .s3, .sftp])
        #expect(ProviderKind.allCases.map(\.id) == ["googleDrive", "oneDrive", "dropbox", "s3", "sftp"])
        #expect(ProviderKind.allCases.map(\.rawValue) == ProviderKind.allCases.map(\.id))
    }

    // MARK: Descriptions

    @Test(arguments: [
        (ProviderKind.googleDrive, "Personal and Shared Drives. Sign in with Google."),
        (ProviderKind.oneDrive, "Personal and business OneDrive. Sign in with Microsoft."),
        (ProviderKind.dropbox, "Sign in with Dropbox."),
        (ProviderKind.s3, "AWS S3 and any S3-compatible storage (Wasabi, MinIO, ...)."),
        (ProviderKind.sftp, "SSH file transfer servers. Password, key file, or agent."),
    ])
    func shortDescription(provider: ProviderKind, description: String) {
        #expect(provider.shortDescription == description)
    }

    // MARK: Wizard fields for credential providers

    @Test func s3FieldsFeedTheRcloneS3ConfigKeys() {
        #expect(ProviderKind.s3.fields == [
            ProviderField(key: "access_key_id", title: "Access Key ID", placeholder: "AKIA...", kind: .text, isOptional: false, defaultValue: nil),
            ProviderField(key: "secret_access_key", title: "Secret Access Key", placeholder: "Secret key", kind: .secret, isOptional: false, defaultValue: nil),
            ProviderField(key: "region", title: "Region", placeholder: "us-east-1", kind: .text, isOptional: true, defaultValue: nil),
            ProviderField(key: "endpoint", title: "Endpoint", placeholder: "https://s3.example.com (S3-compatible only)", kind: .text, isOptional: true, defaultValue: nil),
        ])
    }

    @Test func sftpFieldsCoverEveryAuthRoute() {
        #expect(ProviderKind.sftp.fields == [
            ProviderField(key: "host", title: "Host", placeholder: "ssh.example.com", kind: .text, isOptional: false, defaultValue: nil),
            ProviderField(key: "user", title: "User", placeholder: "username", kind: .text, isOptional: false, defaultValue: nil),
            ProviderField(key: "port", title: "Port", placeholder: "22", kind: .number, isOptional: true, defaultValue: "22"),
            ProviderField(key: "pass", title: "Password", placeholder: "Optional when using keys or ssh-agent", kind: .secret, isOptional: true, defaultValue: nil),
            ProviderField(key: "key_file", title: "Private Key File", placeholder: "~/.ssh/id_ed25519", kind: .path, isOptional: true, defaultValue: nil),
        ])
    }

    /// OAuth providers use the browser flow and present no form fields.
    @Test(arguments: [ProviderKind.googleDrive, ProviderKind.oneDrive, ProviderKind.dropbox])
    func oauthProvidersHaveNoFormFields(provider: ProviderKind) {
        #expect(provider.fields.isEmpty)
    }

    /// A field's identity is its rclone config key.
    @Test func providerFieldIdentityIsItsConfigKey() {
        let field = ProviderField(key: "access_key_id", title: "Access Key ID", placeholder: "AKIA...", kind: .text, isOptional: false, defaultValue: nil)
        #expect(field.id == "access_key_id")
    }

    // MARK: Codable

    /// Providers persist by raw value into config.json; every case must
    /// survive an encode/decode round trip unchanged.
    @Test(arguments: ProviderKind.allCases)
    func providerKindRoundTripsThroughCodable(provider: ProviderKind) throws {
        let encoded = try JSONEncoder().encode(provider)
        #expect(String(decoding: encoded, as: UTF8.self) == "\"\(provider.rawValue)\"")
        let decoded = try JSONDecoder().decode(ProviderKind.self, from: encoded)
        #expect(decoded == provider)
    }
}
