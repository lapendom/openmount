# OpenMount

[![CI](https://github.com/sulthonzh/openmount/actions/workflows/ci.yml/badge.svg)](https://github.com/sulthonzh/openmount/actions/workflows/ci.yml)

Your cloud drives, in Finder, like USB drives.

OpenMount is a small open-source app that lives in your Mac's menu bar
(the bar at the top of the screen). It makes your Google Drive, OneDrive,
Dropbox, S3, or SFTP storage appear in Finder, on your Desktop, and in
every app's open/save dialogs as a real drive - like plugging in a USB
stick, except the files stay in your cloud and stream to your Mac only
as you open them. Your whole cloud drive is never copied to your disk.

If you know Mountain Duck or CloudMounter: the same idea, but open
source, native (SwiftUI, menu bar only, no Dock icon), and free. The
cloud layer is [rclone](https://rclone.org). See
[releases](https://github.com/sulthonzh/openmount/releases) for what is
new.

This is the whole idea:

```mermaid
flowchart LR
    cloud["Your cloud storage<br/>(Google Drive, OneDrive,<br/>Dropbox, S3, SFTP)"]
    stream["OpenMount + rclone<br/>stream each file<br/>only when you open it"]
    drive["A real drive<br/>/Volumes/My Drive"]
    you["You, in Finder<br/>or any app"]
    cache["Small capped cache<br/>(default 5 GB per drive)<br/>remembers recent files"]

    cloud --> stream --> drive --> you
    stream -.-> cache
```

No full-disk sync, nothing uploaded that you did not change, and the
cloud copy always stays the source of truth.

## Getting started (three steps)

1. **Install it** (Homebrew, one command):

   ```bash
   brew tap sulthonzh/tap
   brew trust sulthonzh/tap
   brew install --cask sulthonzh/tap/openmount
   ```

   The `brew trust` step is required by current Homebrew before it uses
   a new tap. No Homebrew? Build
   [from source](#build-from-source) or grab the zip from the
   [latest release](https://github.com/sulthonzh/openmount/releases).

2. **Click the drive icon** that appears in your menu bar. If the helper
   tool rclone is missing, the panel offers to install it for you with
   one click.

3. **Add a drive.** Click the + button, pick your provider (Google
   Drive, OneDrive, Dropbox, S3, or SFTP), sign in with your browser when
   asked, give the drive a name, and click save. Your drive appears at
   `/Volumes/<DriveName>` and works like any other disk.

   The very first mount of a drive asks for your Mac password once
   (macOS keeps `/Volumes` protected; OpenMount creates the drive's
   folder and remembers it, so it never asks again for that drive).

That is the whole loop. Everything below is detail, for when you want it.

## Highlights

Everyday use:

- Native macOS 13+ SwiftUI menu bar app, no Dock icon (`LSUIElement`).
- One-click mount/unmount toggles, "Open in Finder", "Eject All",
  per-drive force unmount, and an error log viewer when a drive fails.
- Smart streaming: files stream in chunks on demand. The local cache is
  size-capped per drive (default 5 GB, 24 h max age) in its own folder
  (excluded from Time Machine), so your SSD never fills up. Clear it any
  time in Settings > Cache.
- Finder-friendly: ignores `.DS_Store` and `._` files; can skip
  `com.apple.*` extended attributes.
- Auto-mount at login, sleep/wake and Wi-Fi drop resilience with
  automatic remounts. Network flaps are debounced into one check and
  surviving drives are never touched mid-session.
  adopts running mounts).
- Safe unmount: before unmounting a drive, OpenMount waits for uploads
  still in flight to finish (bounded, skippable, with the pending count
  shown) and asks rclone to exit gracefully, so interrupted uploads are
  not silently dropped.

Accounts and drives:

- Guided connection wizard: browser sign-in for Google Drive, OneDrive,
  and Dropbox; credential forms for S3 and SFTP. No terminal needed.
- Multiple accounts per provider: add as many Google, Microsoft, or
  Dropbox accounts as you like. Each drive shows which account it
  mounts, and a new drive can reuse an already signed-in account
  without another browser round trip.
- Mount any folder of an account as its own drive (or several folders
  as several drives), with a private cache directory per mount.
- Broken sign-in? Right-click the drive and use "Fix sign-in" to re-run
  the browser flow and remount; OneDrive drives are set up fully
  automatically (drive discovery included).
- Edit Drive: change a drive's settings in place (engine, cache preset
  and limits, read-only, auto-mount) instead of removing and re-adding
  it; saving preserves the drive identity and remounts live.
- Optional rclone **crypt** overlay on any drive: client-side encryption
  with encrypted file and directory names, passwords obscured by
  rclone. Keep the crypt password safe: it cannot be recovered.

Under the hood:

- **Kext-less by default**: the rclone NFS engine mounts without kernel
  extensions, without lowering SIP, and without root. FUSE-T and
  macFUSE are supported as an opt-in backend.
- Per-mount remote-control API on 127.0.0.1 with random basic-auth
  credentials (injected through environment variables, never command
  lines) used for health checks, cache stats, and post-wake refreshes.
- Per-drive log files (mode 600, removed at unmount) for
  troubleshooting.
- Mounts survive app restarts; relaunching adopts them with full
  control (stats, health checks, graceful quit). A mount whose control
  channel is unreachable is remounted to restore it - and the reclaim
  detaches the volume without deleting the mount point, so relaunching
  never triggers the admin password prompt.

## Requirements

- macOS 13 (Ventura) or newer.
- rclone. If missing, first-run onboarding offers a one-click install:
  Homebrew or direct download (checksum-verified) into
  `~/Library/Application Support/OpenMount/bin`.
- Optional: [FUSE-T](https://github.com/macos-fuse-t/fuse-t) (kext-less
  FUSE) if you prefer local-disk semantics over network-volume
  semantics; OpenMount can install it with one admin prompt. macFUSE is
  detected and used only if you select the FUSE engine.

## Install

### Homebrew (recommended)

```bash
brew tap sulthonzh/tap
brew trust sulthonzh/tap
brew install --cask sulthonzh/tap/openmount
```

About signing: the release binary is ad-hoc signed while the Apple
Developer Program enrollment is pending. The cask clears the macOS
quarantine attribute at install time (Homebrew prints a short
disclosure when it does), so the app launches without a Gatekeeper
prompt; the download is sha256-pinned and built by public CI from fully
public source. If you download the zip directly instead, allow the
first launch under System Settings, Privacy and Security, Open Anyway,
or run
`xattr -d com.apple.quarantine /Applications/OpenMount.app`.

### Build from source

You need Xcode Command Line Tools (`xcode-select --install`); full
Xcode is not required.

```bash
git clone https://github.com/sulthonzh/openmount.git
cd openmount
make app        # compile release, assemble OpenMount.app, ad-hoc codesign
make install    # same, then copy to ~/Applications
make run        # debug run straight from the CLI (no bundle needed)
```

The canonical build is `swift build` (Package.swift). Some Command Line
Tools versions ship a broken SwiftPM manifest compiler; `make` uses
`scripts/build.sh`, which invokes `swiftc` directly against the macOS
SDK and works everywhere. Both produce the same binary.

## Using OpenMount

1. First run: the menu bar icon appears (an external drive glyph). Click
   it; if rclone is missing, the popover shows a "Get Started" card that
   opens the onboarding window (install rclone, optionally FUSE-T).
2. Add a connection: "+" in the popover header opens the wizard:
   - Pick a provider. Accounts of that provider you already connected
     are offered for reuse; picking one adds a drive without a second
     sign-in.
   - Sign in with your browser (Google, Microsoft, Dropbox) or fill in
     credentials (S3 access keys, SFTP host/user/key). After sign-in,
     OpenMount shows which account you are signed in as (resolved from
     the provider; rename it if you like).
   - Choose drive name, remote folder (optional: mount only part of the
     account), mount engine, VFS preset, read-only, mount at login;
     advanced settings for cache size, age, chunking, extra rclone
     flags.
   - Optionally enable encryption (rclone crypt) with a generated or
     custom password. Keep that password safe: it cannot be recovered.
   - Test the connection, then save and mount.
3. The volume appears at `/Volumes/<DriveName>`. The first mount under
   `/Volumes` asks for your Mac password once (macOS keeps `/Volumes`
   root-owned); OpenMount remembers the created directory so it never
   asks again for that drive.
4. Toggle drives on and off from the menu bar. Right-click the icon for
   the quit menu; right-click a drive row for Edit Drive, force
   unmount, error logs, and removal.

### What the drive status means

A drive is always in exactly one state, and the row always tells you
which one:

```mermaid
stateDiagram-v2
    direction LR
    [*] --> Off
    Off --> Mounting: you turn the drive on
    Mounting --> On: volume appeared
    Mounting --> Error: timeout, bad sign-in, or a blocked path
    On --> Unmounting: you turn the drive off
    Unmounting --> On: busy (files open), stays mounted with a warning
    Unmounting --> Off: done, uploads finished first
    On --> Error: rclone died unexpectedly
    Error --> Mounting: you retry, or use Fix sign-in
    Error --> Off: you remove the drive

    note right of Unmounting
        While uploads are pending the row shows
        "Waiting for N uploads ..." and you can
        stop waiting from the right-click menu.
    end note
```

- **Off**: the drive exists but is not mounted.
- **Mounting / Unmounting**: a spinner, usually seconds. Unmounting
  waits for pending uploads first (safe unmount).
- **On**: the volume is in Finder. A small warning line under the name
  means something recoverable happened (for example a busy unmount);
  the drive keeps working.
- **Error**: the drive stopped. Right-click it: the error log says why,
  and "Fix sign-in" repairs expired cloud logins without re-entering
  anything.

### What happens in the background

- The default engine runs `rclone nfsmount` in the foreground as a
  child process: rclone serves the remote over NFSv3 on a random
  loopback port and mounts it with the built-in macOS NFS client. No
  kernel extension, no root, nothing listening on the network.
- Unmount always runs `diskutil unmount` first; rclone exits by itself
  once the volume is unmounted. Before that, if uploads are still in
  flight, OpenMount waits for them to finish (or for you to say stop),
  then asks rclone to exit gracefully through its remote-control API so
  the final uploads flush. OpenMount never kills rclone while the mount
  is live.

The safe unmount, step by step:

```mermaid
sequenceDiagram
    actor You
    participant OM as OpenMount
    participant RC as rclone
    participant Mac as macOS

    You->>OM: Turn the drive off
    OM->>RC: How many uploads are pending?
    RC-->>OM: 3 pending
    OM-->>You: Row shows "Waiting for 3 uploads..."
    alt the queue drains (or you stop waiting, or 60 s pass)
        RC-->>OM: 0 pending
        OM->>Mac: Unmount the volume
        Mac-->>OM: Unmounted
        OM->>RC: Exit gracefully (flush the rest)
        RC-->>OM: Exited, writes flushed
        OM-->>You: Drive is off
    end
```
- Mounts log to per-drive files under
  `~/Library/Application Support/OpenMount/logs` (mode 600, removed at
  unmount) and run with null stdio on purpose: this is what lets them
  survive the app quitting.
- Quitting OpenMount leaves mounts running by default (like real
  external drives); relaunching adopts them again. The RC credentials
  that control them persist in
  `~/Library/Application Support/OpenMount/rc-credentials.json`
  (mode 600, removed at unmount). If a surviving mount cannot be
  controlled (credentials or log lost), OpenMount remounts it.
  "Unmount all drives when OpenMount quits" is available in Settings.

### NFS or FUSE (an advanced choice you can ignore)

The default works well for everyone. If you care about the difference:

| | NFS (default) | FUSE (FUSE-T / macFUSE) |
|---|---|---|
| Kernel extension | none | none (FUSE-T) / kext (macFUSE) |
| Extra install | none | FUSE-T or macFUSE |
| Privileges | unprivileged | unprivileged |
| Finder shows | network volume | local disk |
| Notes | rclone's recommended macOS path | FUSE-T: Finder reads may update file modification times (can trigger re-uploads); read-only failures are silent per rclone docs |

NFS mounts carry patient soft semantics (`soft,timeo=600,retrans=2`): a
slow cloud backend absorbs into a longer wait instead of surfacing
"server connection interrupted" errors, and a dead server still fails
within a bounded ~2 minutes. OpenMount runs the rclone NFS server
itself and performs the mount through a branded host alias, so Finder
shows volumes connected to **OpenMount** rather than `localhost`; the
alias (`127.0.0.1 OpenMount` in `/etc/hosts`) is added with one admin
prompt the first time, and declining it simply mounts as `localhost`.

## Security notes

- Drive metadata lives in `config.json`; secrets live in
  `~/Library/Application Support/OpenMount/rclone.conf` (mode 0600),
  exactly like rclone itself stores them: passwords are obscured with
  `rclone obscure`, OAuth tokens are stored as JSON inside that file.
  OpenMount never logs tokens, passwords, RC credentials, or account
  identities. The account label shown in the UI (an email address) is
  display metadata stored in `config.json`. A Keychain-backed secrets
  backend is deliberately deferred: see
  [docs/adr-0001-keychain-secrets.md](docs/adr-0001-keychain-secrets.md)
  for the decision and the future design sketch.
- Exactly two operations ever ask for your administrator password:
  creating a mount point directory under `/Volumes` (`mkdir` + `chown`,
  once per drive) and installing the FUSE-T package (`installer`).
  Both run through the standard macOS authorization dialog; the exact
  shell command is embedded in the request.
- Like the rclone CLI itself, passwords and OAuth tokens passed to
  `rclone config create` (wizard) and `rclone config update` (Fix
  sign-in) appear briefly in process listings (`ps`) of your own user
  session.
  If that matters for your threat model, create the remote manually with
  `rclone config` and point OpenMount at the custom rclone path in
  Settings. Mount-time credentials (the per-mount RC API auth) are never
  in argv: they ride in environment variables.
- Custom OAuth client IDs: `rclone authorize` always uses rclone's
  built-in client. Custom clients require manual setup
  (`rclone config create ... client_id ... client_secret ...` followed by
  `rclone config reconnect remote:` in a terminal) because a token minted
  with the built-in client cannot refresh against a custom one.
- No telemetry, no analytics, no network calls except to your chosen
  cloud providers, rclone's download server, and the FUSE-T GitHub
  release API during installs. To show which account you signed in as,
  OpenMount asks the provider itself (Google Drive `about`, Dropbox
  account info, Microsoft Graph drive discovery for OneDrive; OneDrive
  emails are decoded locally from the token; rclone's own
  `config userinfo` is tried first when the backend supports it)
  using the token it just stored for you - nothing else, nobody else.
  If every lookup fails, you simply type the label yourself.

## FAQ

**Does Spotlight index the mounted drives?**
macOS may index network volumes. To disable it for a volume:
`sudo mdutil -i off /Volumes/<Name>`. OpenMount leaves this choice to
you (it never runs sudo commands silently).

**Why is Finder slow or beachballing when the network is down?**
If the rclone process dies or the Mac loses Wi-Fi mid-operation, Finder
can block on an in-flight operation until it times out; the soft-NFS
mount keeps that window bounded (minutes, not forever). OpenMount
monitors the network and remounts login drives when connectivity
returns. The VFS cache (full mode) keeps recently used files readable
even while offline.

**Does the whole cloud drive get downloaded to my Mac?**
No. Files stream in chunks, and only the parts actually read are
fetched: reads start at a 1 MB chunk (thumbnail-sized, so Finder
previews stay cheap) and double up to 64 MB as a file is read
sequentially. The cache is
capped (default 5 GB and 24 h max age per drive, in a per-drive folder
under Application Support that is excluded from Time Machine). Clear it
any time in Settings > Cache.

**What happens on a slow or flaky connection?**
The NFS mount is soft: reads surface a fast I/O error after bounded
retries instead of hanging Finder (a hard mount could freeze a 1 KB
read for 18 minutes against a dead backend). Cached files stay
readable and writable offline; writes flush back when the connection
returns. rclone keeps its retry quota, so errors may linger ~2 minutes
after a network drop, then self-heal. Read-ahead is off by default so
interactive browsing is never queued behind bulk prefetches.

**Can I use an existing rclone config?**
OpenMount keeps its own `rclone.conf` in its Application Support folder
so it never touches your terminal setup. To adopt an existing remote,
either re-add it through the wizard, or run OpenMount's rclone against
your config file manually (`rclone --config ~/.config/rclone/rclone.conf
config dump` and copy the section). Note that wizard-created sections
are named after the provider (`google-drive`, `google-drive-2`, ...),
not the volume name.

**Can I mount the same account twice?**
Yes. Add a second drive and pick the existing account in the wizard:
both drives share one sign-in. Use the "Remote folder" field to expose
different folders of the account as separate drives. Each mount gets
its own VFS cache directory, and when both are encrypted, each drive
gets its own crypt overlay automatically. Removing one drive never
removes the shared sign-in until the last drive using it is removed.

**What if I unmount while a big upload is running?**
OpenMount shows the pending upload count and waits for the queue to
drain first (up to 60 seconds, or 10 on quit); "Stop waiting for
uploads" ends the wait early. Waiting is the safe default: stopping
means the interrupted upload is picked up again at the next mount.

**macOS 12 or older?**
OpenMount requires macOS 13. Current rclone releases require macOS 12+.

## How OpenMount works inside

For the curious and for contributors: the whole app is one small
Swift module plus rclone child processes. Nothing runs as root, no
kernel extensions, and the only files it writes live in its own
Application Support folder.

```mermaid
flowchart TD
    subgraph APP["OpenMount.app (menu bar, no Dock icon)"]
        UI["SwiftUI<br/>popover, wizard, settings"]
        CORE["Core services<br/>mount lifecycle, rclone control,<br/>OAuth, health checks"]
        UI --> CORE
    end

    subgraph STORE["~/Library/Application Support/OpenMount (mode 0600)"]
        CONFIG["config.json<br/>drives + settings"]
        RCONF["rclone.conf<br/>tokens + obscured secrets"]
        LOGS["logs/<br/>per drive, deleted at unmount"]
    end

    subgraph RCLONE["rclone, one process per mounted drive"]
        RCAPI["remote-control API<br/>loopback only, random per-mount auth"]
        VFSC["VFS cache, capped per drive<br/>(default 5 GB, 24 h)"]
        RCAPI --> VFSC
    end

    CLOUD["Your cloud storage"]
    FINDER["macOS: native volume in Finder,<br/>on the Desktop, in open dialogs"]

    CORE -->|"reads + writes"| CONFIG
    CORE -->|"reads + writes"| RCONF
    CORE -->|"tails"| LOGS
    CORE -->|"spawns and controls"| RCAPI
    VFSC -->|"streams chunks on demand"| CLOUD
    RCLONE -->|"NFS by default (kext-less)<br/>or FUSE"| FINDER
```

Reading it bottom up: each mounted drive is one rclone process that
streams chunks from your cloud on demand, keeps a capped local cache,
and serves the data to macOS as a native volume through NFS (or FUSE
if you choose it). OpenMount itself only orchestrates: it spawns and
supervises those processes, talks to them over a private loopback API,
and stores your drives and sign-ins in its own private folder. The app
can quit at any time: rclone keeps the volume alive, and relaunching
adopts the running mounts again.

## Development

```bash
git clone https://github.com/sulthonzh/openmount.git
cd openmount
make test             # full suite: logic, services against fake binaries,
                      # and SwiftUI views through the ViewProbe inspector
make test-coverage    # suite + per-file coverage table
swift test            # canonical SwiftPM path (Xcode 16+ / healthy toolchains)
```

`open Package.swift` gives you a runnable scheme in Xcode (Xcode 15+).
The bundle metadata used by `make app` lives in `Packaging/Info.plist`.

For a release build meant for other people, replace the ad-hoc
signature with a Developer ID and notarize:

```bash
codesign --force --sign "Developer ID Application: YOUR NAME (TEAMID)" \
    --options runtime --timestamp \
    --entitlements Packaging/entitlements.plist OpenMount.app
spctl -a -t exec OpenMount.app           # should pass
# then notarize with notarytool and staple the ticket
```

App Sandbox is deliberately **disabled**
(`Packaging/entitlements.plist`): OpenMount must spawn rclone
subprocesses, read and write `~/Library/Application Support`, create
mount points, and talk to the system mount table. Distribute outside
the Mac App Store.

### Testing model

The suite runs the ENTIRE OpenMountCore module under a ratcheting line
coverage gate: `scripts/test.sh` instruments with LLVM coverage and
`scripts/check-coverage.sh` fails the run below the threshold in
`scripts/coverage-threshold.txt` (the target is 100% of instrumentable
lines). Three tiers:

1. **Logic** (models, parsers, command builders, state machines) as pure
   Swift Testing suites.
2. **Services** against hermetic fakes: a `SystemBinaries` path table
   points `Shell` at scripted fake `rclone`/`diskutil`/`pgrep`
   executables under a temp root (real processes, scripted behavior, no
   real mounts, no `/Volumes`), and HTTP goes through an injected
   `URLSession` stubbed with `URLProtocol`.
3. **Views** through `ViewProbe` (`Tests/OpenMountTests/support/`), a
   Mirror-based SwiftUI inspector: it traverses rendered view bodies,
   asserts texts, labels, control states and ForEach rows, and invokes
   button actions for real.

Lines that cannot execute in a headless test process (real SMAppService
mutations, popover presentation, `NSApp.terminate`, race windows) are
listed in `scripts/coverage-exclusions.txt` with a written justification
per entry (target 0, cap 55 range-lines - ranges may absorb covered
guard lines for cross-toolchain attribution; the audited set and audit
notes are in the file).

Unit tests verify our code against scripted boundaries; they do not
prove real rclone, real NFS/FUSE mounts, or real OAuth providers. That
stays with the end-to-end pipeline: for the full check (real rclone,
real mount/unmount cycle through the app's own MountManager) run
`./scripts/e2e.sh`, and see
[docs/security-review.md](docs/security-review.md) for the independent
adversarial review this implementation passed.

Project layout:

```
Package.swift            SwiftPM manifest (Xcode / working SwiftPM)
Makefile                 build, test, app bundle, install
scripts/build.sh         direct swiftc build (SwiftPM-free fallback)
scripts/test.sh          Swift Testing runner + coverage gate
scripts/check-coverage.sh  ratcheting gate (threshold + exclusions)
scripts/uncovered.sh      per-file uncovered-line listing
scripts/test-runner/     standalone Swift Testing entry point for the above
scripts/e2e.sh           end-to-end + mechanism checks
scripts/e2e/             end-to-end harness source
Packaging/Info.plist     bundle metadata (LSUIElement, min macOS 13)
Packaging/entitlements.plist
Sources/OpenMount/       app entry: @main App, AppDelegate, AppModel
Sources/OpenMountCore/
  Models/                MountConfig, ProviderCatalog, MountState
  Persistence/           ConfigStore (JSON, atomic, 0600)
  Services/              Shell, RcloneService, MountManager,
                         DependencyManager, OAuthService,
                         NetworkMonitor, LoginItemManager
  Views/                 MenuBarView, AddConnectionView, OnboardingView,
                         SettingsView, Components
  MenuBarController.swift
  Utilities.swift        loggers, sanitizers, ring buffer, privileged runner
Tests/OpenMountTests/    Swift Testing suites
docs/                    security review record
```

Adding a provider: add a case to `ProviderKind`
(`Sources/OpenMountCore/Models/ProviderCatalog.swift`) with its rclone
type, fields, and icon; the wizard picks it up automatically.

## License and acknowledgements

OpenMount is MIT licensed (see `LICENSE`). It would be nothing without:

- [rclone](https://rclone.org) (MIT) - the entire cloud layer.
- [FUSE-T](https://github.com/macos-fuse-t/fuse-t) by Alex Fishman -
  free for personal use; a commercial license applies when embedding it
  in a product. OpenMount only installs it as a system component and
  drives rclone's own FUSE integration.
