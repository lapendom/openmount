#!/bin/bash
# Builds the OpenMount FinderSync extension (the "Refresh with
# OpenMount" Finder context menu) without Xcode: cross-compiles both
# architectures and lipo-merges them into one universal binary (the
# app itself ships universal since v0.5.0), assembles the .appex
# bundle, and ad-hoc signs with the sandbox entitlement (FinderSync
# extensions require App Sandbox ON; the main app stays unsandboxed).
#
# The extension communicates with the main app via
# DistributedNotificationCenter: no XPC, no App Groups, no shared files.
# The main app embeds the .appex inside its PlugIns directory.
#
# Minimum system version 13.0 matches the main app
# (LSMinimumSystemVersion in Packaging/Info.plist). The extension links
# as a plain MH_EXECUTE executable, exactly like every shipping
# FinderSync appex: codesign embeds the sandbox entitlement only into
# executables, and macOS only loads app-extension binaries that are
# true executables. (An earlier revision linked with
# -Xlinker -bundle -Xlinker -dylib to dodge a CLT SDK linking quirk;
# that produced an MH_BUNDLE that signed and verified cleanly while
# silently losing the entitlement - the appex then never loaded, which
# is how v0.6.0 shipped the Finder menu broken. The post-sign checks
# below now hard-fail on both regressions.)
set -euo pipefail
cd "$(dirname "$0")/.."

SDK="$(xcrun --show-sdk-path)"
OUT="build/findersync"
APP="$OUT/OpenMountFinderSync.appex"
EXT_ID="$(python3 scripts/brand.py value bundleIdentifier)"
MIN_TARGET=13.0

rm -rf "$OUT"
mkdir -p "$APP/Contents/MacOS"

echo "==> Compiling the FinderSync extension (arm64 + x86_64)"
for ARCH in arm64 x86_64; do
    swiftc \
        -swift-version 5 \
        -target "${ARCH}-apple-macos${MIN_TARGET}" \
        -sdk "$SDK" \
        -framework FinderSync \
        -framework Foundation \
        -Xlinker -e -Xlinker _NSExtensionMain \
        -emit-executable \
        -o "$OUT/OpenMountFinderSync.${ARCH}" \
        Sources/OpenMountFinderSync/FinderSyncExtension.swift
done

echo "==> Lipo-merging into one universal binary"
lipo -create \
    -output "$APP/Contents/MacOS/OpenMountFinderSync" \
    "$OUT/OpenMountFinderSync.arm64" \
    "$OUT/OpenMountFinderSync.x86_64"
rm -f "$OUT/OpenMountFinderSync.arm64" "$OUT/OpenMountFinderSync.x86_64"

echo "==> Assembling the .appex bundle"
cp Packaging/findersync/Info.plist "$APP/Contents/Info.plist"
PLIST="$APP/Contents/Info.plist"
python3 -c "import re; t=open('$PLIST').read(); t=re.sub(r'\\\$\\(PRODUCT_BUNDLE_IDENTIFIER\\)', '$EXT_ID', t); open('$PLIST','w').write(t)"

echo "==> Ad-hoc signing with the sandbox entitlement"
codesign --force --sign - \
    --entitlements Packaging/findersync/entitlements.plist \
    "$APP"

echo "==> Verifying the appex can actually load (MH_EXECUTE + entitlement)"
# codesign silently drops --entitlements when signing an MH_BUNDLE binary:
# the call succeeds, codesign --verify passes, and the appex ships looking
# perfect while macOS never loads it (no process, no logs, no error).
# That is exactly how v0.6.0 shipped the Finder menu broken on every
# macOS version. A FinderSync appex must be a true MH_EXECUTE executable
# carrying the App Sandbox entitlement; both are asserted here.
ENTITLEMENTS="$(codesign -d --entitlements - "$APP" 2>/dev/null || true)"
if ! grep -q "com.apple.security.app-sandbox" <<<"$ENTITLEMENTS"; then
    echo "FATAL: the sandbox entitlement is missing from the appex signature" >&2
    echo "  codesign embeds entitlements only into MH_EXECUTE binaries." >&2
    echo "  Do not link the extension with -Xlinker -bundle -Xlinker -dylib." >&2
    exit 1
fi
if ! file "$APP/Contents/MacOS/OpenMountFinderSync" | grep -q "executable"; then
    echo "FATAL: the appex binary is not an executable (MH_EXECUTE)" >&2
    echo "  macOS only loads app extensions whose binary is a true executable." >&2
    exit 1
fi
if ! nm -u "$APP/Contents/MacOS/OpenMountFinderSync" 2>/dev/null | grep -q "_NSExtensionMain"; then
    echo "FATAL: the appex binary never boots the extension runtime" >&2
    echo "  Without _NSExtensionMain as the entry point the binary launches," >&2
    echo "  exits immediately without registering its XPC service, and pkd" >&2
    echo "  kills it with 'Connection init failed at lookup' (error 45)." >&2
    exit 1
fi
if ! nm "$APP/Contents/MacOS/OpenMountFinderSync" 2>/dev/null | grep -q 'OBJC_CLASS_\$_FinderSyncExtension'; then
    echo "FATAL: the principal class is not visible to the ObjC runtime" >&2
    echo "  The plist names NSExtensionPrincipalClass FinderSyncExtension;" >&2
    echo "  a Swift class without @objc(FinderSyncExtension) registers only" >&2
    echo "  under its mangled name, NSClassFromString finds nothing, and" >&2
    echo "  -[FIFinderSyncExtension begin] aborts the launched extension." >&2
    exit 1
fi

echo "==> Verifying the universal binary"
lipo -info "$APP/Contents/MacOS/OpenMountFinderSync"
codesign --verify --strict "$APP"

echo "==> Built $APP (universal)"
