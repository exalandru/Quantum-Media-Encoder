# Quantum Media Encoder -- root entry point.
ROOT      := $(abspath $(dir $(lastword $(MAKEFILE_LIST))))
DIST      := $(ROOT)/dist
APP       := $(DIST)/QME.app

.PHONY: help app test install run clean

help:
	@printf '%s\n' \
		'make app            Build dist/QME.app (release binary, ad-hoc signed)' \
		'make test           Run the QMECore test suite' \
		'make install        Copy dist/QME.app to /Applications' \
		'make run            Build and open the app' \
		'make clean          Remove dist/ and the SwiftPM build directory'

app:
	swift build -c release
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	BIN=$$(swift build -c release --show-bin-path); \
	  cp $$BIN/QMEApp $(APP)/Contents/MacOS/QME
	cp Info.plist $(APP)/Contents/Info.plist
	codesign --force --deep -s - $(APP)
	@echo "built $(APP)"

test:
	swift test

install: app
	rm -rf /Applications/QME.app
	cp -R "$(APP)" /Applications/QME.app
	@echo "installed /Applications/QME.app"

run: app
	open "$(APP)"

clean:
	rm -rf "$(DIST)" "$(ROOT)/.build"
