SHELL := /bin/bash
ROOT := $(abspath $(CURDIR))
HELP:
	@echo "iTimer — make targets"
	@echo "  make project   Generate iTimer.xcodeproj from project.yml (needs xcodegen)"
	@echo "  make ipa       Build iTimer-unsigned.ipa (app + PacketTunnel extension, merged)"
	@echo "  make src       Package iTimer-src.zip (clean source tree)"
	@echo "  make all       ipa + src"
	@echo "  make sweetpad  Regenerate the project and build via Sweetpad (Release, unsigned)"
	@echo "  make clean     Remove build/ out/ and generated .xcodeproj"

project:
	xcodegen --spec project.yml

ipa:
	@bash Scripts/build.sh ipa

src:
	@bash Scripts/build.sh src

all: ipa src

sweetpad:
	@command -v xcodegen >/dev/null 2>&1 || { echo "ERROR: xcodegen not found (brew install xcodegen)"; exit 1; }
	xcodegen --spec project.yml
	@command -v sweetpad >/dev/null 2>&1 || { echo "ERROR: sweetpad not found (brew install sweetpad-dev/tap/sweetpad)"; exit 1; }
	sweetpad build --scheme iTimer --configuration Release

clean:
	rm -rf build out iTimer.xcodeproj
	@echo "cleaned."

.PHONY: HELP project ipa src all sweetpad clean
