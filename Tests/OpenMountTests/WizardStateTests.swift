// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors
import Testing
import Foundation
#if canImport(OpenMount)
@testable import OpenMount
#endif

/// Pure wizard state logic for the multi-account flow: stale remote
/// invalidation (the token a saved drive mounts must always match the
/// account the user last signed in with), account reuse selection, and
/// natural credential labels.
@Suite
struct WizardStateTests {

    @Test func invalidateMovesCreatedRemoteToStale() {
        var state = WizardState()
        state.provider = .googleDrive
        state.createdRemoteName = "google-drive"

        state.invalidateCreatedRemote()
        #expect(state.createdRemoteName == nil)
        #expect(state.staleRemoteName == "google-drive")

        // No-op when nothing is queued.
        state.invalidateCreatedRemote()
        #expect(state.staleRemoteName == "google-drive")
    }

    @Test func effectiveRemoteNamePrefersReuseOverCreation() {
        var state = WizardState()
        #expect(state.effectiveRemoteName == nil)
        #expect(!state.isReusingAccount)

        state.createdRemoteName = "gdrive"
        #expect(state.effectiveRemoteName == "gdrive")
        #expect(!state.isReusingAccount)

        state.reusedRemoteName = "gdrive-work"
        #expect(state.effectiveRemoteName == "gdrive-work")
        #expect(state.isReusingAccount)
    }

    @Test func selectResetsAccountStateWhenProviderChanges() {
        var state = WizardState()
        state.provider = .googleDrive
        state.oauthToken = #"{"access_token":"x"}"#
        state.credentials = ["host": "h"]
        state.s3IsAWS = false
        state.reusedRemoteName = "gdrive-work"
        state.accountLabel = "work@example.com"
        state.createdRemoteName = "google-drive"

        // Unchanged provider: no reset, nothing invalidated.
        let unchanged = state.select(provider: .googleDrive)
        #expect(!unchanged)
        #expect(state.oauthToken != nil)
        #expect(state.createdRemoteName == "google-drive")
        #expect(state.staleRemoteName == nil)

        // Changed provider: all account-bound state resets and the
        // created remote is queued for deletion.
        let changed = state.select(provider: .sftp)
        #expect(changed)
        #expect(state.provider == .sftp)
        #expect(state.oauthToken == nil)
        #expect(state.credentials.isEmpty)
        #expect(state.s3IsAWS)
        #expect(state.reusedRemoteName == nil)
        #expect(state.accountLabel == nil)
        #expect(state.createdRemoteName == nil)
        #expect(state.staleRemoteName == "google-drive")
    }

    @Test func suggestedCredentialLabelBuildsSFTPUserAtHost() {
        var state = WizardState()
        state.provider = .sftp
        #expect(state.suggestedCredentialLabel == nil)

        state.credentials["user"] = "sulthonzh"
        #expect(state.suggestedCredentialLabel == nil)

        state.credentials["host"] = "ssh.example.com"
        #expect(state.suggestedCredentialLabel == "sulthonzh@ssh.example.com")

        // Whitespace-only values do not count.
        state.credentials["host"] = "   "
        #expect(state.suggestedCredentialLabel == nil)
    }

    @Test func suggestedCredentialLabelIsNilForNonSFTPProviders() {
        var state = WizardState()
        state.provider = .s3
        state.credentials["access_key_id"] = "AKIAEXAMPLE"
        state.credentials["endpoint"] = "s3.example.com"
        #expect(state.suggestedCredentialLabel == nil)
    }

    @Test func tokenIsRejectedWhenProviderChangedDuringSignIn() {
        // A token captured for one provider must never be paired with
        // another provider's remote or sent to the wrong provider's
        // identity API.
        var state = WizardState()
        state.provider = .googleDrive
        #expect(state.acceptsToken(for: .googleDrive))
        #expect(!state.acceptsToken(for: .dropbox))

        state.select(provider: .dropbox)
        #expect(!state.acceptsToken(for: .googleDrive))
        #expect(state.acceptsToken(for: .dropbox))
    }

    @Test func oneDriveDriveDiscoveryResetsWithTheProvider() {
        // The discovered drive belongs to the OneDrive sign-in: switching
        // providers must drop it together with the token.
        var state = WizardState()
        state.provider = .oneDrive
        state.oneDriveDrive = OneDriveDrive(id: "b!abc", driveType: "personal")
        #expect(state.oneDriveDrive?.id == "b!abc")

        let changed = state.select(provider: .googleDrive)
        #expect(changed)
        #expect(state.oneDriveDrive == nil)
    }

    @Test func remoteCreationRequiresTheOneDriveDrive() {
        // A OneDrive remote without the discovered drive can never mount
        // (rclone NewFs hard-errors), so the wizard must refuse to
        // create one; every other provider is fine without it.
        var state = WizardState()
        state.provider = .googleDrive
        #expect(state.canCreateRemote)

        state.provider = .oneDrive
        #expect(!state.canCreateRemote)
        state.oneDriveDrive = OneDriveDrive(id: "b!abc", driveType: "business")
        #expect(state.canCreateRemote)
    }
}
