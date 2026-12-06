# OpenMount 100% Test Coverage Design

- Date: 2026-12-02
- Status: APPROVED (brainstorming session 2026-12-02; owner approved all sections)
- Scope: unit and UI unit testing for the entire OpenMountCore module

## Context

OpenMount is a macOS 13+ SwiftUI menu bar app (LSUIElement) that mounts cloud
storage (Google Drive, OneDrive, Dropbox, S3, SFTP) as native /Volumes drives
using rclone. It is built and tested with Command Line Tools only: no Xcode,
no third-party dependencies, direct `swiftc` compilation via
`scripts/build.sh` and `scripts/test.sh`. SwiftPM cannot compile the manifest
on the dev machine (undefined `PackageDescription` symbols, verified
2026-12-02), so `swift test` is not the local path and cannot become one.

## Verified baseline (2026-12-02)

The full suite (90 tests, 6 suites) passes in 1.0 s. Coverage measured by
recompiling the exact `scripts/test.sh` source set with
`-profile-generate -profile-coverage-mapping`, running the suite, merging with
`llvm-profdata`, and reporting with `llvm-cov`:

| Module | Instrumented lines | Line coverage |
|---|---|---|
| Views/SettingsView.swift | 786 | 0.00% |
| Views/AddConnectionView.swift | 2238 | 2.68% |
| Views/MenuBarView.swift | 604 | 0.00% |
| Views/OnboardingView.swift | 600 | 0.00% |
| Views/Components.swift | 302 | 0.00% |
| Services/MountManager.swift | 633 | 0.00% |
| Services/DependencyManager.swift | 273 | 0.00% |
| Services/RcloneService.swift | 490 | 36.94% |
| Services/OAuthService.swift | 220 | 29.09% |
| Services/Shell.swift | 436 | 65.14% |
| Persistence/ConfigStore.swift | 196 | 82.14% |
| Models/MountConfig.swift | 150 | 60.67% |
| Models/ProviderCatalog.swift | 65 | 0.00% |
| Models/MountState.swift | 14 | 0.00% |
| Utilities.swift | 141 | 68.09% |
| MenuBarController.swift | 79 | 0.00% |
| Services/LoginItemManager.swift | 34 | 0.00% |
| Services/NetworkMonitor.swift | 52 | 0.00% |
| TOTAL | 7313 | 12.81% |

The mount/unmount lifecycle (`MountManager`), the dependency installer, the
OAuth service execution paths, and every view are effectively untested. The
2.68% on AddConnectionView is its extracted `WizardState` struct only.

## Goals

1. Every instrumentable line in `Sources/OpenMountCore` is executed by the
   test suite (strict 100%).
2. UI behavior is verified in-process: the state-to-view mapping (labels,
   control states, row content, action wiring) is asserted, button actions
   are invoked, and toggle bindings are flipped.
3. The 100% state is enforced permanently by a coverage gate in
   `scripts/test.sh` so it cannot regress silently.
4. The existing 90 tests keep passing at every step; no behavior changes to
   production code except the seams listed below.

## Non-goals

- No XCUITest (requires Xcode, which is not installed and not wanted).
- No third-party dependencies (no ViewInspector vendoring, no SwiftPM).
- No new end-to-end infrastructure: the existing e2e GUI harness, dummy
  cloud backends (`make dev-backend`), and `docs/manual-qa-multi-account.md`
  remain the validation layer for real rclone, real mounts, and real OAuth
  providers.

## Definition of done

- `scripts/test.sh` exits non-zero if any line in `Sources/OpenMountCore`
  is not executed by the suite, except lines listed in a checked-in
  exclusion file with per-entry justification.
- Exclusion file: target 0 entries, hard cap 50 instrumented lines.
- `App.swift` is excluded by construction (it is not part of the test target
  source set).
- `make test-coverage` prints the per-file table for humans; CI runs the
  same gated `scripts/test.sh` on every push.

## Design

### Test tier L: logic (no I/O)

Pure Swift Testing suites (`@Suite`/`@Test`, colocated under
`Tests/OpenMountTests/`) for models (`MountState`, `MountConfig`,
`ProviderCatalog`), parsing, command builders, state machines
(`WizardState` and any newly extracted logic), `Utilities`, and
`ConfigStore` against temp directories. Deterministic and fast.

### Test tier S: services against fake binaries

The boundary OpenMount does not own is the OS: the rclone/diskutil/pgrep
binaries and the network. Tests do not mock OpenMount code; they replace
the binaries and HTTP responses.

- A `Tests/OpenMountTests/fake-bin/` fixture directory contains scripted
  shell executables: fake `rclone` (emits the real log lines the parsers
  expect, such as `NOTICE: Serving remote control on http://127.0.0.1:PORT/`
  and version output; a state file drives mount behavior), fake `diskutil`
  (records unmount calls, flips mount state), fake `pgrep`/`ps`, fake
  `unzip`/`xattr`/`installer`.
- `Shell` still spawns REAL processes, so process launch, stdout/stderr
  streaming, exit statuses, timeouts, and signals are genuinely exercised.
- `RcloneRCClient` and `DependencyManager` accept an injected `URLSession`
  (default `.shared`); tests inject a session backed by `URLProtocol` stubs
  for the rclone RC API, downloads.rclone.org, and the FUSE-T GitHub API.
- Hermeticity: fake binaries resolve through an injected path table, never
  through `PATH`; a test can never reach the real `diskutil` or `/Volumes`.

This tier covers `MountManager` (mount/unmount/reconcile state machine),
`RcloneService`, `OAuthService`, `DependencyManager`, `Shell`, and the RC
client.

### Test tier V: views via ViewProbe (hand-rolled inspector)

A test-only helper (about 300 lines, `Tests/OpenMountTests/support/`)
built on Swift `Mirror` reflection over SwiftUI view values:

- `ViewProbe.findAll(view, of: Text.self)`, button labels, toggle binding
  states, image symbol names, list rows.
- `ViewProbe.tap(button)` invokes the action closure; `ViewProbe.flip(toggle)`
  writes through the Binding; the test then re-renders the body and asserts
  the updated hierarchy.
- Views are constructed with real state objects: a `MountManager` wired to
  fake binaries, a `ConfigStore` on a temp directory, real `WizardState`.
- Assertions target public SwiftUI types only (`Text`, `Button`, `Toggle`,
  `Image`, `ProgressView`, `List`), not private internals, to stay stable
  across macOS versions.

### Production seams (all small, behavior-preserving)

| Seam | Change | Approx. size |
|---|---|---|
| `SystemBinaries` path table | Hardcoded absolute paths (`/usr/sbin/diskutil`, `/usr/bin/pgrep`, `/bin/ps`, `/usr/bin/xattr`, `/usr/bin/unzip`, installer/osascript) route through one injectable lookup with real defaults | ~15 lines |
| URLSession injection | `RcloneRCClient` and `DependencyManager` take a session parameter defaulting to `.shared` | ~10 lines |
| `LoginItemManaging` protocol | Wraps `SMAppService.mainApp` register/unregister/status; production uses the real service | ~20 lines |
| `NetworkMonitor` factories | Injectable creators for `NWPathMonitor` and workspace observers; wake/sleep paths also tested via synthetic `NSWorkspace` notifications | ~10 lines |
| `MenuBarController` extraction | Icon selection (`externaldrive` variants by mount phase) becomes a pure static function; `NSStatusBar` access goes through a factory | ~15 lines |

Each seam is at a genuine system boundary per the testing doctrine: mock or
fake only what you do not own. Internal logic is never mocked.

### Coverage harness

- `scripts/test.sh` compiles with `-profile-generate
  -profile-coverage-mapping` (verified working on the CLT toolchain),
  runs the suite, then `llvm-profdata merge` + `llvm-cov export`.
- A new `scripts/check-coverage.sh` compares per-line coverage against the
  exclusion file and fails on any uncovered non-excluded line.
- New `Makefile` target `test-coverage` prints the per-file table.

### Waves (TDD, each gap closed RED then GREEN, existing tests never broken)

1. Wave 0, foundation: instrumented `test.sh` + coverage gate skeleton,
   `ViewProbe`, `SystemBinaries`, URLSession injection, temp-dir utilities,
   fake-bin fixtures.
2. Wave 1, zero-covered quick wins: `MountState`, `ProviderCatalog`,
   `Utilities`, `MountConfig`, `ConfigStore` to 100%.
3. Wave 2, risky core: `MountManager`, `RcloneService`, `OAuthService`,
   `DependencyManager`, `LoginItemManager`, `NetworkMonitor` (service layer,
   tier S; the last two land with their seams from wave 0).
4. Wave 3, views and controllers: `MenuBarView`, `AddConnectionView`,
   `OnboardingView`, `SettingsView`, `Components`, `MenuBarController`
   (tier V).
5. Wave 4, enforcement: exclusion-file audit, README testing section,
   documented coverage number.

Expected scale: 300 to 400 new tests on top of the current 90. Suite budget:
under 60 seconds wall clock.

## Risks and mitigations

- Mirror-based view introspection can break across macOS versions.
  Mitigation: assert only public SwiftUI types; keep ViewProbe small; the
  e2e GUI harness is the backstop.
- Process-spawning tests can get slow or flaky. Mitigation: fake scripts
  are deterministic and exit immediately; hermetic temp directories; suite
  budget 60 s with per-test assertions on timing where relevant.
- A 100% gate invites exclusion abuse. Mitigation: hard cap 50 lines,
  per-entry justification, exclusion file reviewed in wave 4 and shown in
  `make test-coverage` output.

## Honest limits

Unit tests prove that every line OpenMount owns executes correctly against
scripted boundaries. They do not prove real rclone behavior, real NFS/FUSE
mounts, real OAuth providers, or real System Settings interactions; those
remain covered by the e2e GUI harness, the dummy cloud backends, and the
manual QA checklist. "100% works properly" in this design means: every code
path we own is executed and asserted in tests; system-level correctness is
validated by the existing e2e layer.
