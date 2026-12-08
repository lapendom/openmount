#!/bin/bash
# Builds the OpenMount FSKit file system extension (Milestone 0 of the
# FSKit engine) without Xcode: compiles the extension binary with
# swiftc, assembles the host app + appex bundle structure, ad-hoc signs
# with the fskit entitlement, and installs to /Applications for
# LaunchServices discovery.
#
# Mount usage (after enabling the extension in System Settings ->
# Login Items & Extensions -> File System Extensions):
#   mkdir -p /tmp/omfs-target
#   mount -t openmount <source-dir> /tmp/omfs-target
set -euo pipefail
cd "$(dirname "$0")/.."

SDK="$(xcrun --show-sdk-path)"
OUT="build/fskit"
HOST_APP="/Applications/OpenMountFSHost.app"
EXT_ID="org.openmount.OpenMountFS.appex"
HOST_ID="org.openmount.OpenMountFSHost"

rm -rf "$OUT"
mkdir -p "$OUT/extension" "$OUT/host"

echo "==> Compiling the FSKit extension"
swiftc \
    -swift-version 5 \
    -target arm64-apple-macos26.0 \
    -sdk "$SDK" \
    -framework FSKit \
    -framework Foundation \
    -Onone \
    -emit-executable \
    -o "$OUT/extension/OpenMountFS" \
    Sources/OpenMountFS/OpenMountFS.swift \
    Sources/OpenMountFS/OpenMountFileSystem.swift \
    Sources/OpenMountFS/OMFSItem.swift \
    Sources/OpenMountFS/OpenMountVolume.swift

echo "==> Assembling the appex bundle"
APPEX="$OUT/host/OpenMountFSHost.app/Contents/Extensions/OpenMountFS.appex"
mkdir -p "$APPEX/Contents/MacOS"
cp "$OUT/extension/OpenMountFS" "$APPEX/Contents/MacOS/OpenMountFS"
cp Packaging/fskit/Info.plist "$APPEX/Contents/Info.plist"

echo "==> Signing the appex (ad-hoc, with the fskit entitlement)"
codesign --force --sign - \
    --entitlements Packaging/fskit/entitlements.plist \
    --identifier "$EXT_ID" \
    "$APPEX"

echo "==> Assembling the host app"
# A minimal host: LaunchServices discovers the appex inside the bundle.
cat > "$OUT/host/host-main.swift" <<'SWIFT'
import Foundation
print("OpenMountFSHost: file system extension host. The openmount FSKit")
print("module registers once this app bundle is discovered. Enable it in")
print("System Settings > Login Items & Extensions > File System Extensions.")
SWIFT
swiftc -swift-version 5 -target arm64-apple-macos26.0 -sdk "$SDK" \
    -emit-executable -o "$OUT/host/OpenMountFSHost" "$OUT/host/host-main.swift"

mkdir -p "$OUT/host/OpenMountFSHost.app/Contents/MacOS"
cp "$OUT/host/OpenMountFSHost" "$OUT/host/OpenMountFSHost.app/Contents/MacOS/OpenMountFSHost"
cat > "$OUT/host/OpenMountFSHost.app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key>
	<string>OpenMountFSHost</string>
	<key>CFBundleIdentifier</key>
	<string>HOST_BUNDLE_ID</string>
	<key>CFBundleName</key>
	<string>OpenMountFSHost</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>0.3.1</string>
	<key>CFBundleVersion</key>
	<string>0.3.1</string>
	<key>LSBackgroundOnly</key>
	<true/>
	<key>LSMinimumSystemVersion</key>
	<string>26.0</string>
</dict>
</plist>
PLIST
sed -i '' "s/HOST_BUNDLE_ID/$HOST_ID/" "$OUT/host/OpenMountFSHost.app/Contents/Info.plist"

codesign --force --sign - --identifier "$HOST_ID" \
    "$OUT/host/OpenMountFSHost.app"

echo "==> Installing the file system bundle to /Library/Filesystems"
# The system discovers FSKit modules from .fs bundles under
# /Library/Filesystems (the layout macFUSE uses for its FSKit module).
FS_BUNDLE="/Library/Filesystems/openmount.fs"
HOST_IN_BUNDLE="$FS_BUNDLE/Contents/Resources/OpenMountFSHost.app"
rm -rf /Applications/OpenMountFSHost.app
osascript -e "do shell script \"rm -rf $FS_BUNDLE && mkdir -p $FS_BUNDLE/Contents/Resources && cp -R '$OUT/host/OpenMountFSHost.app' '$FS_BUNDLE/Contents/Resources/'\" with administrator privileges" >/dev/null 2>&1 \
    || { echo "ERROR: could not install to $FS_BUNDLE (needs admin approval)"; exit 1; }

# The .fs bundle root metadata.
cat > /tmp/openmount-fs-root-plist.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleIdentifier</key>
	<string>org.openmount.filesystems.fs.openmount</string>
	<key>CFBundleName</key>
	<string>openmount</string>
	<key>CFBundlePackageType</key>
	<string>fs  </string>
	<key>CFBundleShortVersionString</key>
	<string>0.1</string>
	<key>CFBundleVersion</key>
	<string>1</string>
</dict>
</plist>
PLIST
osascript -e "do shell script \"cp /tmp/openmount-fs-root-plist.plist '$FS_BUNDLE/Contents/Info.plist'\" with administrator privileges" >/dev/null 2>&1

echo "==> Registering with LaunchServices"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
    -f "$HOST_IN_BUNDLE" 2>/dev/null || true

echo "==> Done."
echo "    File system bundle: $FS_BUNDLE"
echo "    Module personality: openmount"
echo "    Mount test: mount -F -t openmount <source-dir> <target-dir>"
