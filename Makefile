# Quantum Media Encoder -- root entry point.
ROOT      := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
DIST      := $(ROOT)/dist
APPNAME   := Quantum Media Encoder.app
# CFBundleVersion: one integer, the repo's commit count (monotonic on this branch). Override with BUILD=<n>.
BUILD     ?= $(shell git -C "$(ROOT)" rev-list --count HEAD)
# QuantumPrerelease: the test-version marker of this build (`rc.1`), read by the in-app update check. Empty for a final: `make app PRERELEASE=`.
PRERELEASE ?= rc.1
APP       := $(DIST)/$(APPNAME)

.PHONY: release help app dmg dmg-background dmg-preview test install run clean

help:
	@printf '%s\n' \
		'make app            Build dist/Quantum Media Encoder.app (release binary, ad-hoc signed)' \
		'make dmg            Package the app into dist/Quantum-Media-Encoder-<version>.dmg' \
		'make dmg-background Re-render the disk image background (rarely needed)' \
		'make dmg-preview    Composite the icons onto the DMG background, to /tmp' \
		'make test           Run the QMECore test suite' \
		'make install        Copy the app to /Applications (refuses while it is running)' \
		'make run            Build and open the app' \
		'make clean          Remove dist/ and the SwiftPM build directory'

app:
	swift build -c release
	rm -rf "$(APP)" "$(DIST)/QME.app"
	mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Resources"
	BIN=$$(swift build -c release --show-bin-path); \
	  cp $$BIN/QMEApp "$(APP)/Contents/MacOS/QME"
	test -n "$(BUILD)" || { echo "BUILD is empty (git rev-list --count HEAD failed)" >&2; exit 1; }
	sed -e 's/__BUILD__/$(BUILD)/g' -e 's/__PRERELEASE__/$(PRERELEASE)/g' Info.plist > "$(APP)/Contents/Info.plist"
	cp assets/icons/icon.icns "$(APP)/Contents/Resources/AppIcon.icns"
	scripts/sign.sh app "$(APP)"
	@echo "built $(APP)"

dmg: app
	APPNAME="$(APPNAME)" "$(ROOT)/scripts/make-dmg.sh"

# The disk image's background. NOT part of `dmg`: the rendered PNGs in assets/dmg are committed,
# so packaging needs no Python and no image libraries.
dmg-background:
	uv run --no-project --with numpy --with pillow python "$(ROOT)/scripts/dmg-background.py"

dmg-preview:
	uv run --no-project --with pillow python "$(ROOT)/scripts/dmg-preview.py"

test:
	TEST_TIMEOUT_S=$${TEST_TIMEOUT_S:-900} TEST_MEM_LIMIT_GB=$${TEST_MEM_LIMIT_GB:-8} scripts/swift-test-guarded.sh

install: app
	@if pgrep -x QME >/dev/null; then echo "Quantum Media Encoder is running: quit it first."; exit 1; fi
	rm -rf "/Applications/$(APPNAME)" /Applications/QME.app
	cp -R "$(APP)" "/Applications/$(APPNAME)"
	@echo "installed /Applications/$(APPNAME)"

run: app
	open "$(APP)"

# The only way to build what gets published: the kind of release is explicit (PRERELEASE=rc.N, or PRERELEASE= for a final), the tree is
# committed, and ../QuantumKit sits on the tag of QUANTUMKIT_VERSION (scripts/release-guard.sh). With QUANTUM_SIGN_IDENTITY set to a
# Developer ID, the app and the image are signed with it, notarized and stapled (scripts/sign.sh); a final requires it.
release:
	@scripts/release-guard.sh "$(origin PRERELEASE)"
	QUANTUM_NOTARIZE=$${QUANTUM_SIGN_IDENTITY:+1} $(MAKE) dmg

clean:
	rm -rf "$(DIST)" "$(ROOT)/.build"
