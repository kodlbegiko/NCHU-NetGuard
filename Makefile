APP_NAME := NCHU-NetGuard.app
LEGACY_APP_NAME := NCHUTraffic.app
BUILD_DIR := build
APP_BUNDLE := $(BUILD_DIR)/$(APP_NAME)
LEGACY_APP_BUNDLE := $(BUILD_DIR)/$(LEGACY_APP_NAME)
INSTALL_DIR ?= $(HOME)/Applications

.PHONY: build build-app build-legacy install install-app install-legacy uninstall uninstall-app uninstall-legacy test clean

# Default target builds the hardened modular SwiftUI app (NCHU-NetGuard.app)
build:
	@case "$(CURDIR)" in \
		*:*) swift build -c release --build-system native ;; \
		*) swift build -c release ;; \
	esac
	mkdir -p $(APP_BUNDLE)/Contents/MacOS
	mkdir -p $(APP_BUNDLE)/Contents/Resources
	cp .build/release/NetGuardApp $(APP_BUNDLE)/Contents/MacOS/NetGuardApp
	cp .build/release/netguard-cli $(APP_BUNDLE)/Contents/Resources/netguard-cli
	cp Apps/NetGuardApp/Info.plist $(APP_BUNDLE)/Contents/Info.plist
	@echo "Built native SwiftUI app at $(APP_BUNDLE)"

# Alias kept for backward compatibility
build-app: build

# Deprecated legacy single-file app (kept for archival reference only)
build-legacy:
	mkdir -p $(LEGACY_APP_BUNDLE)/Contents/MacOS
	mkdir -p $(LEGACY_APP_BUNDLE)/Contents/Resources
	swiftc -O src/main.swift -o $(LEGACY_APP_BUNDLE)/Contents/MacOS/NCHUTraffic
	cp src/Info.plist $(LEGACY_APP_BUNDLE)/Contents/
	cp src/Resources/popover.html $(LEGACY_APP_BUNDLE)/Contents/Resources/
	cp scripts/traffic_monitor.py $(LEGACY_APP_BUNDLE)/Contents/Resources/
	@echo "Built deprecated legacy app at $(LEGACY_APP_BUNDLE)"

install: build
	mkdir -p "$(INSTALL_DIR)"
	rm -rf "$(INSTALL_DIR)/$(APP_NAME)"
	cp -R $(APP_BUNDLE) "$(INSTALL_DIR)/$(APP_NAME)"
	@echo "Installed native SwiftUI app to $(INSTALL_DIR)/$(APP_NAME)"

install-app: install

install-legacy: build-legacy
	mkdir -p "$(INSTALL_DIR)"
	rm -rf "$(INSTALL_DIR)/$(LEGACY_APP_NAME)"
	cp -R $(LEGACY_APP_BUNDLE) "$(INSTALL_DIR)/$(LEGACY_APP_NAME)"
	@echo "Installed deprecated legacy app to $(INSTALL_DIR)/$(LEGACY_APP_NAME)"

uninstall:
	rm -rf "$(INSTALL_DIR)/$(APP_NAME)"
	@echo "Removed $(INSTALL_DIR)/$(APP_NAME)"

uninstall-app: uninstall

uninstall-legacy:
	rm -rf "$(INSTALL_DIR)/$(LEGACY_APP_NAME)"
	@echo "Removed $(INSTALL_DIR)/$(LEGACY_APP_NAME)"

test:
	python3 -m unittest discover -s tests -v
	@case "$(CURDIR)" in \
		*:*) swift test --build-system native ;; \
		*) swift test ;; \
	esac

clean:
	rm -rf $(BUILD_DIR)
