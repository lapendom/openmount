# OpenMount - build, test, bundle, install
#
# The canonical build is `swift build` (Package.swift) when your toolchain's
# SwiftPM works (Xcode, most CLT versions). scripts/build.sh compiles
# directly with swiftc for toolchains whose SwiftPM manifest compiler is
# broken - it produces the same binary and is what these targets use.

APP_NAME := OpenMount
BUNDLE := $(APP_NAME).app
BINARY := build/release/$(APP_NAME)

.PHONY: build test app install run clean

build:
	./scripts/build.sh release

test:
	./scripts/test.sh

# Assemble the .app bundle (LSUIElement menu bar app) with an ad-hoc
# signature. For distribution: codesign with "Developer ID Application:"
# plus notarization (see README).
app: build
	@mkdir -p "$(BUNDLE)/Contents/MacOS"
	@mkdir -p "$(BUNDLE)/Contents/Resources"
	cp "$(BINARY)" "$(BUNDLE)/Contents/MacOS/$(APP_NAME)"
	cp Packaging/Info.plist "$(BUNDLE)/Contents/Info.plist"
	cp Packaging/entitlements.plist "$(BUNDLE)/Contents/Resources/Entitlements.plist"
	cp Packaging/OpenMount.icns "$(BUNDLE)/Contents/Resources/OpenMount.icns"
	codesign --force --sign - --entitlements Packaging/entitlements.plist "$(BUNDLE)"
	@echo "Built $(BUNDLE)"

install: app
	rm -rf ~/Applications/$(BUNDLE)
	cp -R $(BUNDLE) ~/Applications/
	@echo "Installed to ~/Applications/$(BUNDLE)"

# Dev run straight from the CLI (no bundle; same behavior via accessory
# activation policy).
run:
	./scripts/build.sh debug && ./build/debug/OpenMount

clean:
	rm -rf build $(BUNDLE)
