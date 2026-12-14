#!/bin/bash
# End-to-end pipeline check: drives the app's own MountManager against the
# real rclone on this machine (alias remote over the NFS engine).
set -euo pipefail
cd "$(dirname "$0")/.."

ARCH="$(uname -m)"
SDK="$(xcrun --show-sdk-path 2>/dev/null || echo /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk)"
OUT="build/e2e"
mkdir -p "$OUT"

CORE_SOURCES=(
    Sources/OpenMountCore/Utilities.swift
    Sources/OpenMountCore/Models/MountBackend.swift
    Sources/OpenMountCore/Models/VFSSettings.swift
    Sources/OpenMountCore/Models/CloudDrive.swift
    Sources/OpenMountCore/Models/MountConfig.swift
    Sources/OpenMountCore/Models/ProviderCatalog.swift
    Sources/OpenMountCore/Models/MountState.swift
    Sources/OpenMountCore/Models/TransferEvent.swift
    Sources/OpenMountCore/Persistence/ConfigStore.swift
    Sources/OpenMountCore/Services/Shell.swift
    Sources/OpenMountCore/Services/SystemBinaries.swift
    Sources/OpenMountCore/Services/RCCredentialStore.swift
    Sources/OpenMountCore/Services/RcloneService.swift
    Sources/OpenMountCore/Services/DependencyManager.swift
    Sources/OpenMountCore/Services/OAuthService.swift
    Sources/OpenMountCore/Services/ServiceProtocols.swift
    Sources/OpenMountCore/Services/Brand.swift
    Sources/OpenMountCore/Services/MountManager.swift
    Sources/OpenMountCore/Services/NetworkMonitor.swift
    Sources/OpenMountCore/Services/LoginItemManager.swift
    Sources/OpenMountCore/Services/AppUpdateMonitor.swift
    Sources/OpenMountCore/MenuBarController.swift
    Sources/OpenMountCore/Views/Components.swift
    Sources/OpenMountCore/Views/UIStrings.swift
    Sources/OpenMountCore/Views/MenuBarView.swift
    Sources/OpenMountCore/Views/AddConnectionView.swift
    Sources/OpenMountCore/Views/OnboardingView.swift
    Sources/OpenMountCore/Views/SettingsView.swift
)

swiftc \
    -swift-version 5 \
    -target "${ARCH}-apple-macos13.0" \
    -sdk "$SDK" \
    -module-name OpenMountE2E \
    -Onone \
    -emit-executable \
    -o "$OUT/e2e" \
    "${CORE_SOURCES[@]}" \
    scripts/e2e/main.swift

"$OUT/e2e"

# ---- Reviewer-gate mechanism checks (F2): mount survival semantics ----
# 1. PIPE stdio must kill rclone after parent death (the failure mode the
#    app avoids by design): proves the hazard is real and the fix matters.
# 2. The app's actual design (null stdio + --log-file) must keep rclone
#    alive and the mount usable after the parent exits: proves mounts
#    survive app quit as documented.
# Resolve the real rclone binary for this machine: RCLONE wins if set
# (must be an executable file), else /opt/homebrew/bin/rclone (Apple
# Silicon brew), then /usr/local/bin/rclone (Intel brew), then PATH.
if [ -n "${RCLONE:-}" ]; then
    if [ ! -f "$RCLONE" ] || [ ! -x "$RCLONE" ]; then
        echo "E2E: RCLONE is set to '$RCLONE' but is not an executable file" >&2
        exit 1
    fi
    RCLONE_BIN="$RCLONE"
else
    RCLONE_BIN=""
    for candidate in /opt/homebrew/bin/rclone /usr/local/bin/rclone; do
        if [ -f "$candidate" ] && [ -x "$candidate" ]; then
            RCLONE_BIN="$candidate"
            break
        fi
    done
    if [ -z "$RCLONE_BIN" ]; then
        RCLONE_BIN="$(command -v rclone || true)"
    fi
    if [ -z "$RCLONE_BIN" ]; then
        echo "E2E: rclone binary not found; set RCLONE or install rclone (checked /opt/homebrew/bin/rclone, /usr/local/bin/rclone, PATH)" >&2
        exit 1
    fi
fi
# Hand the resolved binary to the Swift harness (main.swift's
# e2eRcloneURL prefers it), so every stand-alone rclone spawn uses
# the same binary the mechanism checks verified.
export RCLONE="$RCLONE_BIN"
E2E_ROOT="$(mktemp -d /tmp/om-e2e-mech.XXXXXX)"
mkdir -p "$E2E_ROOT/src" "$E2E_ROOT/mnt"

# Check 1: pipe stdio (control - expected to die)
python3 - "$E2E_ROOT" "$RCLONE_BIN" <<'PYEOF'
import subprocess, sys, os
root = sys.argv[1]
rclone = sys.argv[2]
p = subprocess.Popen(
    [rclone, "nfsmount", f"{root}/src", f"{root}/mnt",
     "--vfs-cache-mode", "full", "--log-level", "INFO"],
    stdout=subprocess.PIPE, stderr=subprocess.PIPE)
print(p.pid, flush=True)
os._exit(0)
PYEOF
sleep 3
PIPE_PID="$(pgrep -f "nfsmount $E2E_ROOT/src" | head -1 || true)"
echo x > "$E2E_ROOT/mnt/trigger.txt" 2>/dev/null || true
sleep 3
if [ -n "$PIPE_PID" ] && kill -0 "$PIPE_PID" 2>/dev/null; then
    echo "MECH-FAIL: pipe-stdio rclone survived (hazard not reproduced; investigate)"
else
    echo "MECH-PASS: pipe-stdio rclone dies after parent exit (hazard confirmed, avoided by design)"
fi
pkill -f "nfsmount $E2E_ROOT/src" 2>/dev/null || true
sleep 1
diskutil unmount "$E2E_ROOT/mnt" >/dev/null 2>&1 || true

# Check 2: the app's design (null stdio + log file)
( "$RCLONE_BIN" nfsmount "$E2E_ROOT/src" "$E2E_ROOT/mnt" \
    --vfs-cache-mode full --log-level INFO --log-file "$E2E_ROOT/mount.log" \
    > /dev/null 2>&1 < /dev/null & )
sleep 3
SURVIVE_PID="$(pgrep -f "nfsmount $E2E_ROOT/src" | head -1 || true)"
echo y > "$E2E_ROOT/mnt/trigger.txt" && sleep 3
if [ -n "$SURVIVE_PID" ] && kill -0 "$SURVIVE_PID" 2>/dev/null; then
    echo "MECH-PASS: null-stdio + --log-file rclone survives parent exit (mounts survive app quit)"
    MECH_OK=1
else
    echo "MECH-FAIL: null-stdio rclone died - mounts would NOT survive app quit"
    MECH_OK=0
fi
grep -q "NFS Server running" "$E2E_ROOT/mount.log" && echo "MECH-PASS: log file carries the notices the app parses"
diskutil unmount "$E2E_ROOT/mnt" >/dev/null 2>&1 || true
pkill -f "nfsmount $E2E_ROOT/src" 2>/dev/null || true
rm -rf "$E2E_ROOT"

if [ "${MECH_OK:-0}" != "1" ]; then
    echo "E2E: mechanism checks failed"
    exit 1
fi
