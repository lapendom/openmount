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
rm -f "$OUT"/coverage-*.profraw "$OUT"/coverage.profdata "$OUT"/coverage.lcov

CORE_SOURCES=(
    Sources/OpenMountCore/Utilities.swift
    Sources/OpenMountCore/Models/MountBackend.swift
    Sources/OpenMountCore/Models/VFSSettings.swift
    Sources/OpenMountCore/Models/CloudDrive.swift
    Sources/OpenMountCore/Models/MountConfig.swift
    Sources/OpenMountCore/Models/ProviderCatalog.swift
    Sources/OpenMountCore/Models/MountState.swift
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
    Sources/OpenMountCore/MenuBarController.swift
    Sources/OpenMountCore/Views/Components.swift
    Sources/OpenMountCore/Views/MenuBarView.swift
    Sources/OpenMountCore/Views/AddConnectionView.swift
    Sources/OpenMountCore/Views/OnboardingView.swift
    Sources/OpenMountCore/Views/SettingsView.swift
)

TEST_SOURCES=(
    Tests/OpenMountTests/CommandBuilderTests.swift
    Tests/OpenMountTests/ParsingTests.swift
    Tests/OpenMountTests/ConfigStoreTests.swift
    Tests/OpenMountTests/ConfigStoreMoreTests.swift
    Tests/OpenMountTests/BrandTests.swift
    Tests/OpenMountTests/ProtocolAdoptionTests.swift
    Tests/OpenMountTests/WizardStateTests.swift
    Tests/OpenMountTests/MountStateMoreTests.swift
    Tests/OpenMountTests/MountConfigMoreTests.swift
    Tests/OpenMountTests/ProviderCatalogMoreTests.swift
    Tests/OpenMountTests/UtilitiesMoreTests.swift
    Tests/OpenMountTests/ShellTests.swift
    Tests/OpenMountTests/ShellMoreTests.swift
    Tests/OpenMountTests/RCCredentialStoreTests.swift
    Tests/OpenMountTests/support/ViewProbe.swift
    Tests/OpenMountTests/ViewProbeTests.swift
    Tests/OpenMountTests/support/URLProtocolStub.swift
    Tests/OpenMountTests/URLProtocolStubTests.swift
    Tests/OpenMountTests/support/Fixtures.swift
    Tests/OpenMountTests/FixturesTests.swift
    Tests/OpenMountTests/FixturesCleanupTests.swift
    Tests/OpenMountTests/RcloneServiceMoreTests.swift
    Tests/OpenMountTests/OAuthServiceMoreTests.swift
    Tests/OpenMountTests/OAuthResolverTests.swift
    Tests/OpenMountTests/DependencyManagerMoreTests.swift
    Tests/OpenMountTests/MountManagerTests.swift
    Tests/OpenMountTests/MountManagerReauthTests.swift
    Tests/OpenMountTests/MountManagerSlowTests.swift
    Tests/OpenMountTests/LoginItemManagerTests.swift
    Tests/OpenMountTests/NetworkMonitorTests.swift
    Tests/OpenMountTests/ComponentsViewTests.swift
    Tests/OpenMountTests/MenuBarViewTests.swift
    Tests/OpenMountTests/OnboardingViewTests.swift
    Tests/OpenMountTests/AddConnectionViewTests.swift
    Tests/OpenMountTests/SettingsViewTests.swift
    Tests/OpenMountTests/MenuBarControllerTests.swift
    Tests/OpenMountTests/ExclusionChallengeTests.swift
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
    -profile-generate -profile-coverage-mapping \
    -emit-executable \
    -o "$OUT/OpenMountTests" \
    "${CORE_SOURCES[@]}" \
    "${TEST_SOURCES[@]}"

# Core + tests compile into ONE module, so internal (non-public) APIs are
# directly testable - no @testable import required.
# Watchdog: a wedged test (headless AppKit menu tracking once froze the
# main actor) becomes a hard failure instead of an infinite CI hang.
WATCHDOG_TIMEOUT="${OM_TEST_TIMEOUT:-300}"
# Path only: the file must NOT exist until the watchdog fires (mktemp
# would pre-create it and the existence check would always pass).
WATCHDOG_FLAG="$OUT/watchdog.fired"
rm -f "$WATCHDOG_FLAG"
LLVM_PROFILE_FILE="$OUT/coverage-%p.profraw" "$OUT/OpenMountTests" &
TEST_PID=$!
( sleep "$WATCHDOG_TIMEOUT" && touch "$WATCHDOG_FLAG" && kill -TERM "$TEST_PID" 2>/dev/null ) &
WATCHDOG_PID=$!
wait "$TEST_PID"
TEST_EXIT=$?
echo "test-binary exit code: $TEST_EXIT"
kill "$WATCHDOG_PID" 2>/dev/null
# The reaped watchdog returns 143 (SIGTERM'd); under set -e that must
# not kill the script after the tests already passed.
wait "$WATCHDOG_PID" 2>/dev/null || true
if [ -e "$WATCHDOG_FLAG" ]; then
    echo "test.sh: FAIL - the test binary was killed by the ${WATCHDOG_TIMEOUT}s watchdog (wedged test)" >&2
    rm -f "$WATCHDOG_FLAG"
    exit 1
fi
rm -f "$WATCHDOG_FLAG"
if [ "$TEST_EXIT" -ne 0 ]; then
    exit "$TEST_EXIT"
fi

# Coverage: merge profile data, export lcov, run the ratcheting gate.
ls -la "$OUT"/coverage-*.profraw 2>&1 | awk '{print "PROFRAW:", $5, $9}'
xcrun llvm-profdata merge -sparse "$OUT"/coverage-*.profraw -o "$OUT/coverage.profdata"
xcrun llvm-cov export "$OUT/OpenMountTests" \
    -instr-profile="$OUT/coverage.profdata" \
    -format lcov Sources/OpenMountCore > "$OUT/coverage.lcov" 2>/dev/null
scripts/check-coverage.sh "$OUT/coverage.lcov"

# Port uniqueness across test files: the PR #20 scheduling-dependent
# failure class. Cheap check, high diagnostic value.
./scripts/check-stub-ports.sh
