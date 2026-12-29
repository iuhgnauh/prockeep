APP_NAME = ProcKeep
APP_EXEC = ProcKeepApp
CLI_NAME = prockeep
BUNDLE_ID = io.github.iuhgnauh.prockeep
PREFIX ?= $(HOME)/.local
INSTALL_BIN = $(PREFIX)/bin/$(CLI_NAME)
INSTALL_APP = /Applications/$(APP_NAME).app

BUILD_DIR = build
APP_BUNDLE = $(BUILD_DIR)/$(APP_NAME).app
RELEASE_APP_BIN = .build/release/ProcKeepApp
RELEASE_CLI_BIN = .build/release/$(CLI_NAME)
DIST_DIR = dist
METRICS_DIR = .metrics
SIZE_BASELINE = $(METRICS_DIR)/size-baseline
SIGN_IDENTITY ?= $(shell security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/LocalCodeSign/ {print $$2; exit}')
EFFECTIVE_SIGN_IDENTITY = $(if $(strip $(SIGN_IDENTITY)),$(SIGN_IDENTITY),-)

VERSION = 0.0.1
BUILD_NUMBER ?= $(shell if command -v jj >/dev/null 2>&1 && jj root >/dev/null 2>&1; then jj --no-pager log -r 'ancestors(@) ~ root() ~ (empty() & @)' --no-graph -T 'commit_id ++ "\n"' | wc -l | awk '{c=$$1+0; print (c>0?c:1)}'; elif git rev-list --count HEAD >/dev/null 2>&1; then git rev-list --count HEAD; else echo 1; fi)
SIZE_TOLERANCE_PCT = 2
SKIP_SIZE_CHECK ?= 0

.PHONY: all build app cli icon sign verify test record-size check-size check install uninstall dist clean

all: app

build:
	swift build -c release --build-system native --product ProcKeepApp
	swift build -c release --build-system native --product $(CLI_NAME)

cli:
	swift build -c release --build-system native --product $(CLI_NAME)

icon: AppIcon.icns

AppIcon.icns: generate-icon.swift app-icon.svg
	swift generate-icon.swift

app: build icon
	rm -rf "$(APP_BUNDLE)"
	mkdir -p "$(APP_BUNDLE)/Contents/MacOS" "$(APP_BUNDLE)/Contents/Resources"
	cp "$(RELEASE_APP_BIN)" "$(APP_BUNDLE)/Contents/MacOS/$(APP_EXEC)"
	strip -x "$(APP_BUNDLE)/Contents/MacOS/$(APP_EXEC)"
	chmod 755 "$(APP_BUNDLE)/Contents/MacOS/$(APP_EXEC)"
	cp "$(RELEASE_CLI_BIN)" "$(APP_BUNDLE)/Contents/MacOS/$(CLI_NAME)"
	strip -x "$(APP_BUNDLE)/Contents/MacOS/$(CLI_NAME)"
	chmod 755 "$(APP_BUNDLE)/Contents/MacOS/$(CLI_NAME)"
	cp Info.plist "$(APP_BUNDLE)/Contents/Info.plist"
	/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $(VERSION)" "$(APP_BUNDLE)/Contents/Info.plist"
	/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $(BUILD_NUMBER)" "$(APP_BUNDLE)/Contents/Info.plist"
	cp AppIcon.icns "$(APP_BUNDLE)/Contents/Resources/AppIcon.icns"
	cp -R Sources/ProcKeepUI/Resources/*.lproj "$(APP_BUNDLE)/Contents/Resources/"
	$(MAKE) sign

sign:
	codesign --force --sign "$(EFFECTIVE_SIGN_IDENTITY)" --timestamp=none "$(APP_BUNDLE)/Contents/MacOS/$(CLI_NAME)"
	codesign --force --deep --sign "$(EFFECTIVE_SIGN_IDENTITY)" --timestamp=none "$(APP_BUNDLE)"

verify: app
	@test -x "$(APP_BUNDLE)/Contents/MacOS/$(APP_EXEC)"
	@test -x "$(APP_BUNDLE)/Contents/MacOS/$(CLI_NAME)"
	@test ! -L "$(APP_BUNDLE)/Contents/MacOS/$(CLI_NAME)"
	@codesign --verify --deep --strict "$(APP_BUNDLE)"
	@! /usr/libexec/PlistBuddy -c "Print :LSUIElement" "$(APP_BUNDLE)/Contents/Info.plist" 2>/dev/null | grep -qi true
	@"$(APP_BUNDLE)/Contents/MacOS/$(CLI_NAME)" --help >/dev/null
	@echo "Verified $(APP_BUNDLE) and $(CLI_NAME)"

TEST_SCRATCH ?= .build/test-runner

# cfprefsd flushes its application domain several seconds after the runner exits
# and can recreate an empty test plist. Watch that window and remove only an empty
# dictionary so a user-owned preferences file is never touched.
test:
	swift build --build-system native --scratch-path "$(TEST_SCRATCH)" --product $(CLI_NAME)
	swift build --build-system native --scratch-path "$(TEST_SCRATCH)" --product ProcKeepTestRunner
	@set +e; \
	"$$(swift build --build-system native --scratch-path "$(TEST_SCRATCH)" --show-bin-path)/ProcKeepTestRunner"; \
	status=$$?; \
	plist="$(HOME)/Library/Preferences/ProcKeepTestRunner.plist"; \
	i=0; \
	while [ "$$i" -lt 20 ]; do \
		if [ -f "$$plist" ] && [ "$$(/usr/bin/plutil -convert json -o - "$$plist" 2>/dev/null)" = "{}" ]; then \
			rm -f "$$plist"; \
		fi; \
		sleep 0.5; \
		i=$$((i + 1)); \
	done; \
	exit $$status

record-size: app
	@mkdir -p "$(METRICS_DIR)"
	@app_bytes=$$(stat -f%z "$(APP_BUNDLE)/Contents/MacOS/$(APP_EXEC)"); \
	cli_bytes=$$(stat -f%z "$(APP_BUNDLE)/Contents/MacOS/$(CLI_NAME)"); \
	total=$$((app_bytes + cli_bytes)); \
	echo "$$total" > "$(SIZE_BASELINE)"; \
	echo "Recorded size baseline: $$total bytes (app=$$app_bytes, cli=$$cli_bytes)"

check-size: app
	@if [ "$(SKIP_SIZE_CHECK)" = "1" ]; then echo "Skipping binary size check (SKIP_SIZE_CHECK=1)"; exit 0; fi
	@test -f "$(SIZE_BASELINE)" || { echo "Missing $(SIZE_BASELINE); run 'make record-size' first"; exit 1; }
	@baseline=$$(cat "$(SIZE_BASELINE)"); \
	app_bytes=$$(stat -f%z "$(APP_BUNDLE)/Contents/MacOS/$(APP_EXEC)"); \
	cli_bytes=$$(stat -f%z "$(APP_BUNDLE)/Contents/MacOS/$(CLI_NAME)"); \
	total=$$((app_bytes + cli_bytes)); \
	max_allowed=$$((baseline * (100 + $(SIZE_TOLERANCE_PCT)) / 100)); \
	echo "Binary size: $$total bytes (baseline=$$baseline, max=$$max_allowed)"; \
	test "$$total" -le "$$max_allowed" || { echo "Binary size regression exceeds $(SIZE_TOLERANCE_PCT)%"; exit 1; }

check: test verify check-size

install: app
	@osascript -e 'tell application "$(APP_NAME)" to quit' >/dev/null 2>&1 || true
	@sleep 0.5
	@pkill -x "$(APP_EXEC)" >/dev/null 2>&1 || true
	mkdir -p "/Applications" "$(PREFIX)/bin"
	rm -rf "$(INSTALL_APP)"
	cp -R "$(APP_BUNDLE)" "$(INSTALL_APP)"
	rm -f "$(INSTALL_BIN)"
	cp -p "$(INSTALL_APP)/Contents/MacOS/$(CLI_NAME)" "$(INSTALL_BIN)"
	chmod 755 "$(INSTALL_BIN)"
	codesign --force --sign "$(EFFECTIVE_SIGN_IDENTITY)" --timestamp=none "$(INSTALL_BIN)"
	@echo "Installed $(INSTALL_APP) and $(INSTALL_BIN)"

uninstall:
	@pkill -x "$(APP_EXEC)" >/dev/null 2>&1 || true
	rm -rf "$(INSTALL_APP)"
	rm -f "$(INSTALL_BIN)"
	@echo "Uninstalled $(APP_NAME) and $(CLI_NAME)"

dist: check
	mkdir -p "$(DIST_DIR)"
	rm -f "$(DIST_DIR)/$(APP_NAME)-$(VERSION)-arm64.zip" "$(DIST_DIR)/$(APP_NAME)-$(VERSION)-arm64.zip.sha256"
	ditto -c -k --sequesterRsrc --keepParent "$(APP_BUNDLE)" "$(DIST_DIR)/$(APP_NAME)-$(VERSION)-arm64.zip"
	(cd "$(DIST_DIR)" && shasum -a 256 "$(APP_NAME)-$(VERSION)-arm64.zip" > "$(APP_NAME)-$(VERSION)-arm64.zip.sha256")
	@echo "Packaged $(DIST_DIR)/$(APP_NAME)-$(VERSION)-arm64.zip"
	@cat "$(DIST_DIR)/$(APP_NAME)-$(VERSION)-arm64.zip.sha256"

clean:
	rm -rf "$(BUILD_DIR)" "$(DIST_DIR)" AppIcon.iconset AppIcon.icns .build
