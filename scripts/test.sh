#!/bin/bash
# Run the OpenMount test suite without SwiftPM (see scripts/build.sh).
# Uses Swift Testing, the framework shipped with the Command Line Tools.
set -euo pipefail
cd "$(dirname "$0")/.."

ARCH="$(uname -m)"
SDK="$(xcrun --show-sdk-path 2>/dev/null || echo /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk)"
FW="/Library/Developer/CommandLineTools/Library/Developer/Frameworks"
OUT="build/tests"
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

TEST_SOURCES=(
    Tests/OpenMountTests/CommandBuilderTests.swift
    Tests/OpenMountTests/ParsingTests.swift
    Tests/OpenMountTests/ConfigStoreTests.swift
    Tests/OpenMountTests/WizardStateTests.swift
    Tests/OpenMountTests/ShellTests.swift
    scripts/test-runner/TestRunner.swift
)

# The Swift Testing macro plugin ships with the toolchain, not the framework.
PLUGIN_ARGS=()
PLUGIN="/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib"
if [ ! -f "$PLUGIN" ]; then
    PLUGIN="$(find /Library/Developer/CommandLineTools/usr/lib/swift/host/plugins -name 'libTestingMacros.dylib' 2>/dev/null | head -1)"
fi
if [ -n "${PLUGIN:-}" ]; then
    PLUGIN_ARGS+=(-load-plugin-library "$PLUGIN")
fi

swiftc \
    -swift-version 5 \
    -target "${ARCH}-apple-macos13.0" \
    -sdk "$SDK" \
    -F "$FW" \
    -Xlinker -rpath -Xlinker "$FW" \
    -Xlinker -rpath -Xlinker "/Library/Developer/CommandLineTools/Library/Developer/usr/lib" \
    -module-name OpenMountTests \
    ${PLUGIN_ARGS[@]+"${PLUGIN_ARGS[@]}"} \
    -Onone \
    -emit-executable \
    -o "$OUT/OpenMountTests" \
    "${CORE_SOURCES[@]}" \
    "${TEST_SOURCES[@]}"

# Core + tests compile into ONE module, so internal (non-public) APIs are
# directly testable - no @testable import required.
"$OUT/OpenMountTests"
