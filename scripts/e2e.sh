#!/bin/bash
# End-to-end pipeline check: drives the app's own MountManager against the
# real rclone on this machine (alias remote over the NFS engine).
set -euo pipefail
cd "$(dirname "$0")/.."

ARCH="$(uname -m)"
SDK="$(xcrun --show-sdk-path 2>/dev/null || echo /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk)"
OUT="build/e2e"
if [ -z "${OPENMOUNT_TEST_RCLONE:-}" ]; then
    OPENMOUNT_TEST_RCLONE="$(command -v rclone || true)"
fi
if [ -z "$OPENMOUNT_TEST_RCLONE" ]; then
    OPENMOUNT_TEST_RCLONE="$HOME/Library/Application Support/OpenMount/bin/rclone"
fi
test -x "$OPENMOUNT_TEST_RCLONE" || { echo "Set OPENMOUNT_TEST_RCLONE to an executable rclone binary." >&2; exit 1; }
export OPENMOUNT_TEST_RCLONE
mkdir -p "$OUT"

CORE_SOURCES=(
    Sources/OpenMountCore/Utilities.swift
    Sources/OpenMountCore/Models/MountConfig.swift
    Sources/OpenMountCore/Models/ProviderCatalog.swift
    Sources/OpenMountCore/Models/MountState.swift
    Sources/OpenMountCore/Persistence/ConfigStore.swift
    Sources/OpenMountCore/Services/Shell.swift
    Sources/OpenMountCore/Services/RcloneService.swift
    Sources/OpenMountCore/Services/DependencyManager.swift
    Sources/OpenMountCore/Services/OAuthService.swift
    Sources/OpenMountCore/Services/MountManager.swift
    Sources/OpenMountCore/Services/NetworkMonitor.swift
    Sources/OpenMountCore/Services/LoginItemManager.swift
    Sources/OpenMountCore/MenuBarController.swift
    Sources/OpenMountCore/FinderRefreshService.swift
    Sources/OpenMountCore/Views/Components.swift
    Sources/OpenMountCore/Views/MenuBarView.swift
    Sources/OpenMountCore/Views/DriveToolsView.swift
    Sources/OpenMountCore/Views/AddConnectionView.swift
    Sources/OpenMountCore/Views/OnboardingView.swift
    Sources/OpenMountCore/Views/SettingsView.swift
)

TARGET="$OUT/e2e"
EXTRA_FLAGS=()
if [ "${1:-}" = "--gui" ]; then
    APP="$OUT/OpenMountIntegrationTests.app"
    mkdir -p "$APP/Contents/MacOS"
    cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>OpenMount Integration Tests</string>
  <key>CFBundleIdentifier</key><string>org.openmount.integration-tests</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleExecutable</key><string>OpenMountIntegrationTests</string>
  <key>CFBundleVersion</key><string>1</string>
</dict></plist>
PLIST
    TARGET="$APP/Contents/MacOS/OpenMountIntegrationTests"
    EXTRA_FLAGS=(-D OPENMOUNT_GUI_E2E)
fi

swiftc ${EXTRA_FLAGS[@]+"${EXTRA_FLAGS[@]}"} \
    -swift-version 5 \
    -target "${ARCH}-apple-macos13.0" \
    -sdk "$SDK" \
    -module-name OpenMountE2E \
    -Onone \
    -emit-executable \
    -o "$TARGET" \
    "${CORE_SOURCES[@]}" \
    scripts/e2e/main.swift

if [ "${1:-}" = "--gui" ]; then
    codesign --force --sign - "$APP"
    printf 'Built %s/%s\n' "$PWD" "$APP"
    exit 0
fi

"$OUT/e2e"
if [ "${1:-}" = "--core-only" ]; then exit 0; fi

# ---- Reviewer-gate mechanism checks (F2): mount survival semantics ----
# 1. PIPE stdio must kill rclone after parent death (the failure mode the
#    app avoids by design): proves the hazard is real and the fix matters.
# 2. The app's actual design (null stdio + --log-file) must keep rclone
#    alive and the mount usable after the parent exits: proves mounts
#    survive app quit as documented.
E2E_ROOT="$(mktemp -d /tmp/om-e2e-mech.XXXXXX)"
mkdir -p "$E2E_ROOT/src" "$E2E_ROOT/mnt"

# Check 1: pipe stdio (control - expected to die)
python3 - "$E2E_ROOT" <<'PYEOF'
import subprocess, sys, os
root = sys.argv[1]
p = subprocess.Popen(
    [os.environ["OPENMOUNT_TEST_RCLONE"], "nfsmount", f"{root}/src", f"{root}/mnt",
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
( "$OPENMOUNT_TEST_RCLONE" nfsmount "$E2E_ROOT/src" "$E2E_ROOT/mnt" \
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
