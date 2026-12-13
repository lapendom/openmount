// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: Copyright (c) 2026 OpenMount contributors

import SwiftUI

/// The view-copy catalog: the user-facing text the view layer shows,
/// kept in one file so a fork changes copy here and never in view
/// logic (FORKING.md, "Strings").
///
/// What belongs here: text a person reads on screen - titles, labels,
/// buttons, placeholders, tooltips, alerts, status and error text,
/// panel prompts, menu and window titles. What stays out: data (paths,
/// identifiers, rclone keys, SF Symbol names), log lines, and copy the
/// model layer owns (ProviderKind.displayName and its relatives).
///
/// Two types, chosen by the surface that renders the text:
/// - `LocalizedStringKey`: passed straight to a SwiftUI view or
///   modifier (Text, Button, Label, Toggle, Picker, a text field's
///   title, .help, .alert). SwiftUI resolves a key through the
///   localization table, so a localization translates these.
/// - `String`: text that travels any other way - AppKit (menus, panels,
///   alerts), scene titles (Window), this app's view helpers
///   (LabeledRow, PickerOption, reviewRow), and messages that pass
///   through view logic. SwiftUI shows these verbatim.
///
/// scripts/check-ui-strings.py enforces the contract in CI: no
/// user-facing literal in a view-layer file, every entry consumed in
/// Sources/, a String entry never passed where SwiftUI takes a key,
/// view tests comparing against these constants. Its header states
/// exactly what it can and cannot detect.
///
/// Naming: say what the text is or does from the reader's side
/// (`forceUnmount`, `noDrivesYet`), camelCase, no abbreviations beyond
/// those the copy itself uses. An entry that interpolates anything but
/// a Brand constant is a function that takes the plain values and owns
/// every word, so pluralization stays here. Each entry is one expression
/// (no multi-line branching), which keeps the coverage of a consumer
/// the coverage of the entry.
enum UIStrings {
    // MARK: - Shared (more than one view)

    static let cancel = LocalizedStringKey("Cancel")
    static let installWithHomebrew = LocalizedStringKey("Install with Homebrew")
    static let notInstalled = LocalizedStringKey("Not installed")

    // MARK: - Menu bar (MenuBarView, MenuBarController, App.swift)

    static let readOnly = LocalizedStringKey("RO")
    static let noDrivesYet = LocalizedStringKey("No cloud drives yet")
    static let noDrivesHint = LocalizedStringKey("Mount Google Drive, OneDrive, Dropbox, S3 or SFTP as a volume on your Mac.")
    static let ejectAll = LocalizedStringKey("Eject All")
    static let addConnection = LocalizedStringKey("Add Connection")
    static let getStarted = LocalizedStringKey("Get Started")
    static let restart = LocalizedStringKey("Restart")
    static let updateInstalledGeneric = LocalizedStringKey("An updated version of \(Brand.appName) is installed")
    static let settings = LocalizedStringKey("Settings")
    static let quit = LocalizedStringKey("Quit")
    static let openInFinder = LocalizedStringKey("Open in Finder")
    static let fixSignIn = LocalizedStringKey("Fix sign-in...")
    static let refreshFolder = LocalizedStringKey("Refresh Folder...")
    static let forceUnmount = LocalizedStringKey("Force Unmount")
    static let stopWaiting = LocalizedStringKey("Stop waiting for uploads")
    static let showErrorLog = LocalizedStringKey("Show Error Log")
    static let removeDrive = LocalizedStringKey("Remove Drive...")
    static let confirmRemoval = LocalizedStringKey("Remove")
    static let removeFromCloudOnly = LocalizedStringKey("This deletes the connection settings (rclone remote). Files already uploaded to the cloud are untouched.")
    static let addCloudDrive = LocalizedStringKey("Add a cloud drive")
    static let rcloneNotInstalled = LocalizedStringKey("rclone is not installed")
    static let encryptedWithCrypt = LocalizedStringKey("Encrypted with rclone crypt")
    static let editDrive = LocalizedStringKey("Edit Drive...")
    static let editDriveHelp = LocalizedStringKey("Change this drive's name, folder, engine, cache, or schedule without removing it")
    static let fixSignInHelp = LocalizedStringKey("Opens the provider's sign-in page again and stores the fresh token for this account, then remounts")
    static let showUploadQueue = LocalizedStringKey("Show Upload Queue...")
    static let showUploadQueueHelp = LocalizedStringKey("Pending uploads, retries, and failures from this drive's log")
    static let stopWaitingHelp = LocalizedStringKey("Ends the upload drain at its next check; the unmount then proceeds with the pending uploads aborted")
    static let offline = LocalizedStringKey("Offline")
    static let offlineDriveHelp = LocalizedStringKey("Saves stay on this Mac until the network returns.")
    static let networkOfflineBanner = "Network offline - drives may be unresponsive"
    static let refreshFolderPanelMessage = "Choose a folder to reload its listing from the server."
    static let refreshFolderPrompt = "Refresh"
    static let aboutMenuTitle = "About \(Brand.appName)"
    static let quitMenuTitle = "Quit \(Brand.appName)"
    static let newConnectionWindowTitle = "New Connection"
    static let settingsWindowTitle = "\(Brand.appName) Settings"
    static let onboardingWindowTitle = "Get Started"

    static func rcloneProblem(_ message: String) -> String {
        "rclone problem: \(message)"
    }

    static func updateInstalled(_ version: String) -> LocalizedStringKey {
        "\(Brand.appName) \(version) is installed"
    }

    static func mountedRatio(_ mountedCount: Int, _ total: Int) -> LocalizedStringKey {
        "\(mountedCount)/\(total) mounted"
    }

    static func vfsCacheUsage(_ size: String) -> LocalizedStringKey {
        "VFS cache \(size)"
    }

    static func offlineUploadsWaiting(_ count: Int) -> LocalizedStringKey {
        "Offline - \(count) upload\(count == 1 ? "" : "s") waiting on this Mac"
    }

    static func removeDriveTitle(_ name: String) -> LocalizedStringKey {
        "Remove \(name)?"
    }

    static func accountKeptExplanation(_ others: Int) -> LocalizedStringKey {
        "Only this drive is removed; the account's sign-in is kept because \(others) other drive\(others == 1 ? "" : "s") still use\(others == 1 ? "s" : "") it. Files already uploaded to the cloud are untouched."
    }

    static func refreshFolderPanelTitle(_ drive: String) -> String {
        "Refresh a Folder on \(drive)"
    }

    // MARK: - Add connection (AddConnectionView)

    static let connected = LocalizedStringKey("Connected")
    static let accountMissing = LocalizedStringKey("This account's connection is missing from rclone.conf (the config may have been reset or restored). Sign in again to recreate it - then pick the account.")
    static let everyDriveText = LocalizedStringKey("Every drive mounts as a real volume under /Volumes - no full-disk syncing, files stream on demand.")
    static let sshAgentTip = LocalizedStringKey("Tip: if you use ssh-agent, password and key file can stay empty.")
    static let keepPasswordsSafe = LocalizedStringKey("Keep these passwords safe - they CANNOT be recovered or reset. Losing them makes the drive's contents permanently unreadable.")
    static let back = LocalizedStringKey("Back")
    static let continue_ = LocalizedStringKey("Continue")
    static let addDrive = LocalizedStringKey("Add Drive")
    static let testConnection = "Test Connection"
    static let signedIn = LocalizedStringKey("Signed in - account authorized")
    static let waitingForSignIn = LocalizedStringKey("Waiting for you to finish signing in ...")
    static let testingDescription = LocalizedStringKey("Testing signs in, lists the root folder, and (for OAuth) refreshes the token - it verifies everything end to end before the drive is saved.")
    static let chooseAProvider = "Choose a provider"
    static let connectYourAccount = "Connect your account"
    static let driveOptions = "Drive options"
    static let encryption = "Encryption"
    static let reviewAndSave = "Review and save"
    static let somethingWentWrong = LocalizedStringKey("Something went wrong")
    static let ok = LocalizedStringKey("OK")
    static let oauthTokenMissing = "Sign in first - the OAuth token is missing."
    static let oneDriveLookupFailed = "Could not look up your OneDrive drive (the connection needs it). Check the network, then sign in again."
    static let account = "Account"
    static let connection = "Connection"
    static let accountPickerFootnote = "Pick a saved sign-in to add another drive without authorizing again, or add a new one."
    static let newAccountOption = "New account - sign in"
    static let newConnectionOption = "New connection - enter credentials"
    static let theSavedAccount = "the saved account"
    static let accountLabel = "Account label"
    static let accountLabelFootnote = "Shown next to the drive in the menu bar so multiple accounts stay distinguishable."
    static let credentialLabelExample = "e.g. Work, Personal"
    static let service = "Service"
    static let awsS3 = "AWS S3"
    static let s3Compatible = "S3-compatible (Wasabi, MinIO, ...)"
    static let choose = LocalizedStringKey("Choose...")
    static let choosePrompt = "Choose"
    static let lookingUpOneDriveDrive = "Looking up your OneDrive drive ..."
    static let savingSignIn = "Saving the sign-in ..."
    static let identifyingAccount = "Identifying the account ..."
    static let driveName = "Drive name"
    static let googleDrivePlaceholder = LocalizedStringKey("Google Drive")
    static let wholeDrivePlaceholder = LocalizedStringKey("Whole drive (root)")
    static let remoteFolder = "Remote folder"
    static let remoteFolderFootnote = "Optional: mount only this folder of the account instead of its whole root (e.g. Photos). Combine with account reuse to expose different folders as separate drives."
    static let customMountPath = "Custom mount path"
    static let customPathPlaceholder = LocalizedStringKey("/Users/you/mounts/drive")
    static let customMountPathFootnote = "Leave off to mount under /Volumes (first mount asks for your Mac password once)."
    static let customMountPathContainerFootnote = "Leave off to mount in the app's Volumes folder. Custom paths must be inside that folder."
    static let mountEngine = "Mount engine"
    static let readOnlyMount = LocalizedStringKey("Read-only mount")
    static let mountAtLogin = LocalizedStringKey("Mount automatically when \(Brand.appName) starts")
    static let streamingPreset = "Streaming preset (VFS cache)"
    static let advancedCacheSettings = LocalizedStringKey("Advanced cache and transfer settings")
    static let skipAppleXattrs = LocalizedStringKey("Skip com.apple.* extended attributes")
    static let extraRcloneFlags = "Extra rclone flags"
    static let extraFlagsFootnote = "Whitespace separated; appended verbatim to the mount command."
    static let extraFlagsPlaceholder = LocalizedStringKey("--vfs-read-chunk-streams 4")
    static let encryptThisDrive = LocalizedStringKey("Encrypt this drive (rclone crypt)")
    static let encryptDirectoryNames = LocalizedStringKey("Encrypt directory names")
    static let fileNameHandling = "File name handling"
    static let fileNameHandlingFootnote = "How file names appear in the cloud."
    static let passwordRow = "Password"
    static let password = LocalizedStringKey("Password")
    static let passwordFootnote = "Client-side encryption. Files are unreadable in the cloud without it."
    static let generateStrongPassword = LocalizedStringKey("Generate Strong Password")
    static let useFileNameSalt = LocalizedStringKey("Use a file-name salt (password2)")
    static let salt = "Salt"
    static let optionalSalt = LocalizedStringKey("Optional salt")
    static let provider = "Provider"
    static let folder = "Folder"
    static let volume = "Volume"
    static let engineRow = "Engine"
    static let streaming = "Streaming"
    static let access = "Access"
    static let readOnlyValue = "Read-only"
    static let start = "Start"
    static let mountsAtLogin = "Mounts at login"
    static let mountNow = LocalizedStringKey("Mount now")
    static let testing = "Testing ..."
    static let testAgain = "Test Again"
    static let browse = LocalizedStringKey("Browse")
    static let signInAgain = LocalizedStringKey("Sign in again")
    static let cancelSignIn = LocalizedStringKey("Cancel sign-in")
    static let signInFlowNote = LocalizedStringKey("Opens your browser for the official sign-in flow. \(Brand.appName) never sees your password; it only stores the resulting access token in your local rclone config (mode 600).")

    static func connectionMissing(_ name: String) -> String {
        "The connection \"\(name)\" is missing from rclone.conf. Sign in again to recreate it, then retry."
    }

    static func signInTargetChanged(signedIn: String, current: String) -> String {
        "You signed in with \(signedIn), but the wizard now targets \(current). Start the \(current) sign-in again."
    }

    static func stepIndicator(step: Int, total: Int) -> LocalizedStringKey {
        "Step \(step) of \(total)"
    }

    static func mountPathConflict(drive: String, path: String) -> String {
        "\(drive) already mounts at \(path). Choose a different folder or drive name."
    }

    static func driveCountSuffix(_ count: Int) -> String {
        " - \(count) drives"
    }

    static func savedSignInFootnote(_ title: String) -> String {
        "Reuses the saved sign-in for \(title) - no new authorization needed."
    }

    static func requiredFields(_ list: String) -> LocalizedStringKey {
        "Required: \(list)"
    }

    static func mountPathFootnote(_ path: String) -> String {
        "Shown in Finder; mounts at \(path)"
    }

    static func maxCacheSize(_ gigabytes: Int) -> LocalizedStringKey {
        "Max cache size: \(gigabytes) GB"
    }

    static func cacheMaxAge(_ hours: Int) -> LocalizedStringKey {
        "Cache max age: \(hours) h"
    }

    static func readChunkSize(_ megabytes: Int) -> LocalizedStringKey {
        "Read chunk size: \(megabytes) MB"
    }

    static func readAhead(_ megabytes: Int) -> LocalizedStringKey {
        "Read ahead: \(megabytes) MB (full mode)"
    }

    static func cacheCapSuffix(_ gigabytes: Int) -> String {
        " - cache cap \(gigabytes) GB"
    }

    static func cryptSummary(_ filenameEncryption: String) -> String {
        "rclone crypt - \(filenameEncryption)"
    }

    static func signedInAs(_ account: String) -> LocalizedStringKey {
        "Signed in as \(account)"
    }

    static func browserSignInInstructions(_ provider: String) -> LocalizedStringKey {
        "Your browser has opened the \(provider) sign-in page. Complete it there, and this window will continue automatically."
    }

    static func signInWith(_ provider: String) -> LocalizedStringKey {
        "Sign in with \(provider)"
    }

    // MARK: - Settings (SettingsView)

    static let general = LocalizedStringKey("General")
    static let engine = LocalizedStringKey("Engine")
    static let cache = LocalizedStringKey("Cache")
    static let about = LocalizedStringKey("About")
    static let behavior = LocalizedStringKey("Behavior")
    static let customRclone = LocalizedStringKey("Custom rclone location")
    static let fuseBackends = LocalizedStringKey("FUSE backends (optional)")
    static let checking = LocalizedStringKey("Checking ...")
    static let detected = LocalizedStringKey("Detected")
    static let cacheFiles = LocalizedStringKey("Cache files")
    static let credits = LocalizedStringKey("Credits")
    static let startAtLogin = LocalizedStringKey("Start \(Brand.appName) at login")
    static let startup = LocalizedStringKey("Startup")
    static let remountOnWake = LocalizedStringKey("Re-mount drives after wake / network recovery")
    static let unmountOnQuit = LocalizedStringKey("Unmount all drives when \(Brand.appName) quits")
    static let restartNote = LocalizedStringKey("By default mounts keep running when \(Brand.appName) quits (like external drives). At the next launch \(Brand.appName) adopts them again.")
    static let restartNoteUnmountByDefault = LocalizedStringKey("By default \(Brand.appName) unmounts all drives when it quits. Turn this off to keep mounts running across restarts; at the next launch \(Brand.appName) adopts them again.")
    static let showCacheUsage = LocalizedStringKey("Show VFS cache usage in the drive list")
    static let menuBar = LocalizedStringKey("Menu bar")
    static let status = LocalizedStringKey("Status")
    static let path = LocalizedStringKey("Path")
    static let checkForRcloneUpdates = LocalizedStringKey("Check for rclone updates")
    static let download = LocalizedStringKey("Download")
    static let reDetect = LocalizedStringKey("Re-detect")
    static let rclone = LocalizedStringKey("rclone")
    static let rcloneSearchOrder = LocalizedStringKey("Search order: custom path below, ~/Library/Application Support/\(Brand.supportDirectoryName)/bin, /opt/homebrew/bin, /usr/local/bin, PATH.")
    static let rcloneBundledFooter = LocalizedStringKey("rclone is bundled with this app.")
    static let rclonePathPlaceholder = LocalizedStringKey("/path/to/rclone")
    static let useThisPath = LocalizedStringKey("Use this path")
    static let notMounted = LocalizedStringKey("not mounted")
    static let cacheNoDrivesYet = LocalizedStringKey("No drives yet.")
    static let perDriveCacheUsage = LocalizedStringKey("Per-drive VFS cache usage")
    static let openCacheFolderInFinder = LocalizedStringKey("Open cache folder in Finder")
    static let clearAllVfsCaches = LocalizedStringKey("Clear all VFS caches")
    static let unmountAllBeforeClearing = LocalizedStringKey("Unmount all drives first - clearing the cache while mounted could discard pending uploads.")
    static let license = LocalizedStringKey("License")
    static let rcloneMIT = LocalizedStringKey("rclone (MIT)")
    static let project = LocalizedStringKey("Project")
    static let viewSource = LocalizedStringKey("View source")
    static let copyright = LocalizedStringKey("Copyright")
    static let openSourceNote = LocalizedStringKey("\(Brand.appName) is open source and delegates all cloud protocols to rclone. Mounts use the rclone NFS engine by default: kext-less, unprivileged, and zero-dependency. FUSE-T or macFUSE can be used instead for local-disk semantics.")
    static let openSourceNoteNFSOnly = LocalizedStringKey("\(Brand.appName) is open source and delegates all cloud protocols to rclone. Mounts use the rclone NFS engine by default: kext-less, unprivileged, and zero-dependency.")
    static let howMountingWorks = LocalizedStringKey("How mounting works")
    static let rcloneWebsite = LocalizedStringKey("rclone.org")
    static let fuseTCredit = LocalizedStringKey("FUSE-T")
    static let fuseTGitHub = LocalizedStringKey("github.com/macos-fuse-t/fuse-t")
    static let fuseTLicenseNote = LocalizedStringKey("FUSE-T is free for personal use; a commercial license applies when embedding it in a product. \(Brand.appName) only installs it as a system component and drives rclone's own FUSE integration.")
    static let fuseTDetectOnlyLicenseNote = LocalizedStringKey("FUSE-T is free for personal use; a commercial license applies when embedding it in a product. \(Brand.appName) never installs FUSE-T; it only detects an existing installation and drives rclone's own FUSE integration.")
    static let fuseTName = "FUSE-T (kext-less)"
    static let macFUSEName = "macFUSE (kext)"
    static let rcloneInstalledMessage = "rclone installed."
    static let rcloneUpdatedMessage = "rclone updated."
    static let cacheClearedMessage = "Cache cleared."
    static func fuseTInstallNote(_ command: String) -> LocalizedStringKey {
        "The NFS engine works without either. FUSE-T install: \(command)"
    }
    static let fuseBackendsNote = LocalizedStringKey("The NFS engine works without either.")
    static func rcloneVersion(_ version: String) -> LocalizedStringKey {
        "rclone \(version.isEmpty ? "installed" : "v\(version)")"
    }
    static func cacheExplanation(_ directory: String) -> LocalizedStringKey {
        "Each drive keeps its VFS cache in a private folder under \(directory) (excluded from Time Machine). Caps per drive are set in each drive's options (default: \(Brand.defaultCacheMaxSizeGB) GB, \(Brand.defaultCacheMaxAgeHours) h)."
    }
    static func cacheClearFailed(_ error: String) -> String {
        "Some cache files could not be removed: \(error)"
    }
    static func legacyCacheClearFailed(_ error: String) -> String {
        "Some legacy cache files could not be removed: \(error)"
    }

    // MARK: - Onboarding (OnboardingView)

    static let onboardingDescription = LocalizedStringKey("Mount Google Drive, OneDrive, Dropbox, S3 and SFTP as native volumes - powered by rclone, streaming on demand, nothing synced to your whole disk.")
    static let rcloneEngine = LocalizedStringKey("rclone engine (required)")
    static let fuseT = LocalizedStringKey("FUSE-T (optional)")
    static let working = LocalizedStringKey("Working ...")
    static let macFUSE = LocalizedStringKey("macFUSE")
    static let ready = LocalizedStringKey("Ready")
    static let welcomeTitle = LocalizedStringKey("Welcome to \(Brand.appName)")
    static let rcloneIntroduction = LocalizedStringKey("rclone is the battle-tested open-source engine behind every mount. \(Brand.appName) installs it into its own Application Support folder (no system changes).")
    static let rcloneBundledMissing = LocalizedStringKey("rclone is bundled inside \(Brand.appName), but the binary is missing. Reinstall \(Brand.appName) to restore it.")
    static let downloadWithoutHomebrew = LocalizedStringKey("Download (no Homebrew needed)")
    static let skipForNow = LocalizedStringKey("Skip for now")
    static let done = LocalizedStringKey("Done")
    static let fuseOptionalNote = LocalizedStringKey("Optional: \(Brand.appName)'s default NFS engine needs no FUSE, no kernel extensions, and no Recovery-Mode changes. FUSE-T only matters if you prefer drives that appear as local disks instead of network volumes.")
    static let installFuseT = LocalizedStringKey("Install FUSE-T")
    static let fuseDetected = LocalizedStringKey("Detected. \(Brand.appName) will use it only when a drive is set to the FUSE engine.")
    static let macFUSENotInstalled = LocalizedStringKey("Not installed. Installing macFUSE requires lowering system security (Recovery Mode) on Apple Silicon; \(Brand.appName) never does that for you. Use the NFS engine or FUSE-T instead.")
    static func rcloneInstalled(_ version: String, at path: String) -> LocalizedStringKey {
        "Installed - rclone \(version.isEmpty ? "" : "v\(version)") at \(path)"
    }

    // MARK: - Status components (Components.swift)

    static let mounted = LocalizedStringKey("Mounted")
    static let mounting = LocalizedStringKey("Mounting ...")
    static let unmounting = LocalizedStringKey("Unmounting ...")
    static let unmounted = LocalizedStringKey("Unmounted")
    static let external = LocalizedStringKey("· external")
    static let copy = LocalizedStringKey("Copy")
    static let retryMount = LocalizedStringKey("Retry Mount")
    static let close = LocalizedStringKey("Close")
    static let noUploadsPending = LocalizedStringKey("No uploads pending")
    static let noQueueEvents = LocalizedStringKey("No upload retries or failures in the recent log.")
    static func engineTag(_ backend: ResolvedBackend) -> LocalizedStringKey {
        "· \(backend == .fuse ? "FUSE" : "NFS")"
    }
    static func uploadingTag(_ pending: Int) -> LocalizedStringKey {
        "· uploading \(pending)"
    }
    static func mountingElapsed(_ seconds: Int) -> LocalizedStringKey {
        "Mounting (\(seconds)s) ..."
    }
    static func waitingForUploads(_ pending: Int) -> LocalizedStringKey {
        "Waiting for \(pending) \(pending == 1 ? "upload" : "uploads") ..."
    }
    static func errorMessage(_ message: String) -> LocalizedStringKey {
        "Error: \(message)"
    }
    static func rcloneLogTitle(_ drive: String) -> LocalizedStringKey {
        "rclone log - \(drive)"
    }
    static func uploadQueueTitle(_ drive: String) -> LocalizedStringKey {
        "Uploads - \(drive)"
    }
    static func uploadingCount(_ pending: Int) -> LocalizedStringKey {
        "uploading \(pending)"
    }
    static func uploadsPendingNote(_ pending: Int) -> LocalizedStringKey {
        "upload\(pending == 1 ? "" : "s") pending in the writeback queue"
    }
}
