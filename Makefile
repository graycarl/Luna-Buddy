XCODEBUILD ?= xcodebuild
XCODEGEN ?= xcodegen
INSTALL_DIR ?= /Applications

XCODE_OPTIONS = -project LunaBuddy.xcodeproj -scheme LunaBuddy -destination 'platform=macOS,arch=arm64'
DERIVED_DATA = $(CURDIR)/.build/make
PRODUCT = $(DERIVED_DATA)/release/Build/Products/Release/LunaBuddy.app
APP_NAME = Luna Buddy.app
APP = build/$(APP_NAME)

.PHONY: build test package install run project clean

build:
	$(XCODEBUILD) $(XCODE_OPTIONS) -configuration Release -derivedDataPath "$(DERIVED_DATA)/release" build
	mkdir -p build
	rm -rf "$(APP)"
	ditto "$(PRODUCT)" "$(APP)"

test:
	$(XCODEBUILD) $(XCODE_OPTIONS) -configuration Debug -derivedDataPath "$(DERIVED_DATA)/test" -parallel-testing-enabled NO test

package: build
	codesign --verify --strict "$(APP)"
	@set -e; \
	version=$$(plutil -extract CFBundleShortVersionString raw "$(APP)/Contents/Info.plist"); \
	archive="build/Luna Buddy $$version.zip"; \
	ditto -c -k --sequesterRsrc --keepParent "$(APP)" "$$archive.tmp"; \
	mv -f "$$archive.tmp" "$$archive"; \
	printf '%s\n' "$$archive"

install: build
	mkdir -p "$(INSTALL_DIR)"
	@set -e; \
	destination="$(INSTALL_DIR)/$(APP_NAME)"; \
	stage=$$(mktemp -d "$(INSTALL_DIR)/.luna-buddy-install.XXXXXX"); \
	trap 'if [ -d "$$stage/previous.app" ] && [ ! -e "$$destination" ] && [ ! -L "$$destination" ]; then mv "$$stage/previous.app" "$$destination" || exit 1; fi; rm -rf "$$stage"' EXIT; \
	ditto "$(APP)" "$$stage/$(APP_NAME)"; \
	codesign --verify --strict "$$stage/$(APP_NAME)"; \
	if [ -e "$$destination" ] || [ -L "$$destination" ]; then \
		bundle_id=$$(plutil -extract CFBundleIdentifier raw "$$stage/$(APP_NAME)/Contents/Info.plist"); \
		if [ -L "$$destination" ] || [ "$$(plutil -extract CFBundleIdentifier raw "$$destination/Contents/Info.plist" 2>/dev/null || true)" != "$$bundle_id" ]; then \
			printf 'Refusing to replace %s (not a Luna Buddy app bundle).\n' "$$destination" >&2; exit 1; \
		fi; \
		mv "$$destination" "$$stage/previous.app"; \
	fi; \
	mv "$$stage/$(APP_NAME)" "$$destination"; \
	printf 'Installed %s\n' "$$destination"
	@if [ -t 0 ]; then \
		while printf 'Launch Luna Buddy now? [Y/n] ' && IFS= read -r answer; do \
			case "$$answer" in \
				''|[Yy]|[Yy][Ee][Ss]) open "$(INSTALL_DIR)/$(APP_NAME)"; exit $$? ;; \
				[Nn]|[Nn][Oo]) break ;; \
			esac; \
		done; \
	fi

run: build
	open "$(APP)"

project:
	$(XCODEGEN) generate

clean:
	rm -rf "$(DERIVED_DATA)" "$(APP)"
	@if [ -d build ]; then find build -maxdepth 1 -type f \( -name 'Luna Buddy *.zip' -o -name 'Luna Buddy *.zip.tmp' \) -delete; fi
