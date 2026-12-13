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
    # The FinderSync extension source: compiled into the single-module
    # test binary (module-name OpenMountTests) so its runtime wiring
    # (principal-class lookup, menu, notification hop) is covered by
    # the 100% gate. The app binary itself never contains it; the
    # appex build lives in scripts/build-findersync.sh.
    Sources/OpenMountFinderSync/FinderSyncExtension.swift
)

TEST_SOURCES=(
    Tests/OpenMountTests/CommandBuilderTests.swift
    Tests/OpenMountTests/ParsingTests.swift
    Tests/OpenMountTests/ConfigStoreTests.swift
    Tests/OpenMountTests/ConfigStoreMoreTests.swift
    Tests/OpenMountTests/BrandTests.swift
    Tests/OpenMountTests/FinderSyncExtensionTests.swift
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
    Tests/OpenMountTests/AppUpdateMonitorTests.swift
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
    -framework FinderSync \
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
# Run AppKit-heavy suites in separate processes. The controllers can
# start an AppKit event loop while the rest of the suite is still active.
# Every group uses the same coverage-instrumented binary.
WATCHDOG_TIMEOUT="${OM_TEST_TIMEOUT:-300}"
TEST_BINARY="$OUT/OpenMountTests"

run_test_group() {
    local group="$1"
    shift
    local log="$OUT/test-$group.log"
    local watchdog_flag="$OUT/watchdog-$group.fired"
    local test_exit=0
    rm -f "$watchdog_flag"
    printf 'Running test group: %s\n' "$group"

    LLVM_PROFILE_FILE="$OUT/coverage-%p.profraw" "$TEST_BINARY" "$@" > "$log" 2>&1 &
    local test_pid=$!
    ( sleep "$WATCHDOG_TIMEOUT" && touch "$watchdog_flag" && kill -TERM "$test_pid" 2>/dev/null ) &
    local watchdog_pid=$!
    wait "$test_pid" || test_exit=$?
    kill "$watchdog_pid" 2>/dev/null || true
    wait "$watchdog_pid" 2>/dev/null || true
    cat "$log"

    if [ -e "$watchdog_flag" ]; then
        echo "test.sh: FAIL - $group did not finish within $WATCHDOG_TIMEOUT seconds" >&2
        return 1
    fi
    if [ "$test_exit" -ne 0 ]; then
        return "$test_exit"
    fi
    if ! grep -Eq 'Test run with [0-9]+ tests? .*passed after' "$log"; then
        echo "test.sh: FAIL - $group exited before Swift Testing completed" >&2
        return 1
    fi
}

view_suites='AddConnectionViewTests|ComponentsViewTests|MenuBarViewTests|OnboardingViewTests|SettingsViewTests'
appkit_suites='MenuBarControllerTests|ExclusionChallengeTests'
expected=$("$TEST_BINARY" --list-tests | wc -l)
run_test_group views --filter "$view_suites"
# The AppKit group runs serialized: MenuBarControllerTests and
# ExclusionChallengeTests share swizzled NSOpenPanel.runModal state
# and can wedge each other's process exit under parallel mode (the
# "exited before Swift Testing completed" flake class; observed 1-in-3
# before this fix, 14/14 stable serialized).
run_test_group appkit --filter "$appkit_suites" --no-parallel
run_test_group core --skip "$view_suites|$appkit_suites"
completed=$(awk '/Test run with [0-9]+ tests? .*passed after/ {n += $5} END {print n+0}' \
    "$OUT/test-views.log" "$OUT/test-appkit.log" "$OUT/test-core.log")
if [ "$completed" -ne "$expected" ]; then
    echo "test.sh: FAIL - completed $completed of $expected tests" >&2
    exit 1
fi

# Coverage: merge profile data, export lcov, run the ratcheting gate.
ls -la "$OUT"/coverage-*.profraw 2>&1 | awk '{print "PROFRAW:", $5, $9}'
xcrun llvm-profdata merge -sparse "$OUT"/coverage-*.profraw -o "$OUT/coverage.profdata"
xcrun llvm-cov export "$OUT/OpenMountTests" \
    -instr-profile="$OUT/coverage.profdata" \
    -format lcov Sources/OpenMountCore Sources/OpenMountFinderSync > "$OUT/coverage.lcov" 2>/dev/null
scripts/check-coverage.sh --self-test
scripts/check-coverage.sh "$OUT/coverage.lcov"

# Port uniqueness across test files: the PR #20 scheduling-dependent
# failure class. Cheap check, high diagnostic value.
./scripts/check-stub-ports.sh

# View-copy gate: every user-facing string the view layer renders comes
# from the UIStrings catalog, every catalog entry has a consumer, and
# view tests compare against catalog constants - so a fork rebrands
# copy in one file without editing view logic or breaking the suite.
# The self-test first: a gate rule that goes blind must fail loudly.
python3 scripts/check-ui-strings.py --self-test
python3 scripts/check-ui-strings.py --quiet

# Repo invariants: source-list parity (build/test/e2e), plain-ASCII
# punctuation across tracked text files, and Pure-OSS guard in Sources/.
# Self-test first so a broken check fails loudly.
python3 scripts/check-repo-invariants.py --self-test
python3 scripts/check-repo-invariants.py
