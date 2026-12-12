SHELL := /bin/bash
ROOT := $(abspath $(CURDIR))
HELP:
	@echo "iTimer — make targets"
	@echo "  make project   Generate iTimer.xcodeproj from project.yml (needs xcodegen)"
	@echo "  make freesign   Build iTimer-FreeSign-unsigned.ipa (single target, free-sign friendly)"
	@echo "  make full       Build iTimer-Full-unsigned.ipa (app + PacketTunnel extension)"
	@echo "  make src        Package iTimer-src.zip (clean source tree)"
	@echo "  make all        project + freesign + full + src"
	@echo "  make clean      Remove build/ out/ and generated .xcodeproj"

project:
	@bash Scripts/build.sh --no-op 2>/dev/null || xcodegen --spec project.yml

freesign:
	@bash Scripts/build.sh freesign

full:
	@bash Scripts/build.sh full

src:
	@bash Scripts/build.sh src

all: project freesign full src

sweetpad:
	@command -v xcodegen >/dev/null 2>&1 || { echo "ERROR: xcodegen not found (brew install xcodegen)"; exit 1; }
	xcodegen --spec project.yml
	@command -v sweetpad >/dev/null 2>&1 || { echo "ERROR: sweetpad not found (brew install sweetpad-dev/tap/sweetpad)"; exit 1; }
	sweetpad build --scheme iTimer-FreeSign --configuration Release

clean:
	rm -rf build out iTimer.xcodeproj
	@echo "cleaned."

.PHONY: HELP project freesign full src all sweetpad clean
