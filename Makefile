# OpenMount - build, test, bundle, install
#
# The canonical build is `swift build` (Package.swift) when your toolchain's
# SwiftPM works (Xcode, most CLT versions). scripts/build.sh compiles
# directly with swiftc for toolchains whose SwiftPM manifest compiler is
# broken - it produces the same binary and is what these targets use.

# Single source of truth: the app name is Brand.swift's appName (read
# at build time by scripts/brand.py). The bundle name, the executable
# name, and the stamped Info.plist identity all follow it. The build
# artifact keeps a fixed internal name (like the Swift module name).
APP_NAME := $(shell python3 scripts/brand.py value appName)
ifeq ($(strip $(APP_NAME)),)
$(error brand.py failed to read appName - check python3 and Sources/OpenMountCore/Services/Brand.swift)
endif
BUNDLE := $(APP_NAME).app
BINARY := build/release/OpenMount

.PHONY: build test app install run clean

build:
	./scripts/build.sh release

# Local dummy cloud backends (S3-compatible + SFTP on the svr1 Docker
# engine, reached over the tailnet). Zero cloud accounts needed for
# development and wizard-flow testing.
dev-backend:
	docker compose -f scripts/dev-backend/docker-compose.yml up -d
	@sleep 4 && ./scripts/dev-backend/seed.sh

dev-backend-stop:
	docker compose -f scripts/dev-backend/docker-compose.yml down

dev-backend-logs:
	docker compose -f scripts/dev-backend/docker-compose.yml logs -f

test:
	./scripts/test.sh

test-coverage:
	./scripts/test.sh
	@xcrun llvm-cov report build/tests/OpenMountTests \
	    -instr-profile=build/tests/coverage.profdata Sources/OpenMountCore

# Assemble the .app bundle (LSUIElement menu bar app) with an ad-hoc
# signature. Ad-hoc is the permanent stance; signed releases are a
# fork capability (see .github/workflows/release.yml).
# The app icon compiles from Packaging/AppIcon.iconset when present
# (icon-less forks skip the step cleanly).
app: build
	@mkdir -p "$(BUNDLE)/Contents/MacOS"
	@mkdir -p "$(BUNDLE)/Contents/Resources"
	cp "$(BINARY)" "$(BUNDLE)/Contents/MacOS/$(APP_NAME)"
	cp Packaging/Info.plist "$(BUNDLE)/Contents/Info.plist"
	@python3 scripts/brand.py stamp "$(BUNDLE)/Contents/Info.plist"
ifneq ($(wildcard Packaging/AppIcon.iconset),)
	@iconutil --convert icns Packaging/AppIcon.iconset --output "$(BUNDLE)/Contents/Resources/AppIcon.icns"
endif
	cp Packaging/entitlements.plist "$(BUNDLE)/Contents/Resources/Entitlements.plist"
	@# Embed the FinderSync extension (the Finder right-click menu).
	@# Hard-fail: the extension is a claimed feature; a silent skip
	@# would ship a bundle without the Finder menu item.
	./scripts/build-findersync.sh
	mkdir -p "$(BUNDLE)/Contents/PlugIns"
	cp -R build/findersync/OpenMountFinderSync.appex "$(BUNDLE)/Contents/PlugIns/"
	codesign --force --sign - --entitlements Packaging/entitlements.plist "$(BUNDLE)"
	@# The Finder menu is a claimed feature: hard-fail if the appex is
	@# missing from the finished bundle or the embedding broke any
	@# signature (codesign --deep walks into the nested appex).
	@test -d "$(BUNDLE)/Contents/PlugIns/OpenMountFinderSync.appex" || { echo "FATAL: the FinderSync appex is not embedded in the app bundle" >&2; exit 1; }
	codesign --verify --deep --strict "$(BUNDLE)"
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
