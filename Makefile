APP_NAME := NCHUTraffic.app
BUILD_DIR := build
APP_BUNDLE := $(BUILD_DIR)/$(APP_NAME)
INSTALL_DIR ?= $(HOME)/Applications

.PHONY: build install uninstall test clean

build:
	mkdir -p $(APP_BUNDLE)/Contents/MacOS
	mkdir -p $(APP_BUNDLE)/Contents/Resources
	swiftc -O src/main.swift -o $(APP_BUNDLE)/Contents/MacOS/NCHUTraffic
	cp src/Info.plist $(APP_BUNDLE)/Contents/
	cp src/Resources/popover.html $(APP_BUNDLE)/Contents/Resources/
	cp scripts/traffic_monitor.py $(APP_BUNDLE)/Contents/Resources/

install: build
	mkdir -p "$(INSTALL_DIR)"
	rm -rf "$(INSTALL_DIR)/$(APP_NAME)"
	cp -R $(APP_BUNDLE) "$(INSTALL_DIR)/$(APP_NAME)"
	@echo "Installed to $(INSTALL_DIR)/$(APP_NAME)"

uninstall:
	rm -rf "$(INSTALL_DIR)/$(APP_NAME)"
	@echo "Removed $(INSTALL_DIR)/$(APP_NAME)"

test:
	python3 -m unittest discover -s tests -v
	@case "$(CURDIR)" in \
		*:*) swift test --build-system native ;; \
		*) swift test ;; \
	esac

clean:
	rm -rf $(BUILD_DIR)
