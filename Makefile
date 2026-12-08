# Signing with a real identity keeps the keychain items across rebuilds. With
# none on the machine the build is ad-hoc signed, and macOS asks for the
# keychain again after each install.
IDENTITY ?= $(shell security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development|Developer ID Application/ {print $$2; exit}')
ifeq ($(strip $(IDENTITY)),)
IDENTITY := -
endif

BUILD := build
APP := $(BUILD)/Build/Products/Release/Engelbart Recorder.app
DEBUG_APP := $(BUILD)/Build/Products/Debug/Engelbart Recorder.app
DEST := /Applications/Engelbart Recorder.app
# What the app was called before; removed on install so only one copy runs.
OLD := /Applications/OmiImport.app
XCODEBUILD := xcodebuild -project OmiImport.xcodeproj -scheme OmiImport -derivedDataPath $(BUILD) \
	CODE_SIGN_IDENTITY="$(IDENTITY)" -quiet
LSREGISTER := /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

# The phone app is signed by Xcode for Mathetic, PBC's paid Apple developer
# team (its account signed in to Xcode), whose development profiles last a
# year. A free personal team's last 7 days.
TEAM ?= PXTW9U7WV9
PHONE := xcodebuild -project OmiImport.xcodeproj -scheme OmiRelay -derivedDataPath $(BUILD) -quiet
PHONE_APP := $(BUILD)/Build/Products/Release-iphoneos/OmiRelay.app
ARCHIVE := $(BUILD)/OmiRelay.xcarchive

.PHONY: project build debug test install uninstall clean phone phone-install testflight mailbox

project:
	xcodegen generate --quiet

build: project
	$(XCODEBUILD) -configuration Release build

debug: project
	$(XCODEBUILD) -configuration Debug build

test:
	cd Core && swift test

# The release product is unregistered once installed, so macOS never starts
# the build-folder copy in place of the one in /Applications.
install: build
	-pkill -x OmiImport
	-pkill -x "Engelbart Recorder"
	rm -rf "$(DEST)" "$(OLD)"
	ditto "$(APP)" "$(DEST)"
	-perl -e 'alarm 10; exec @ARGV' $(LSREGISTER) -u "$(CURDIR)/$(APP)" 2>/dev/null
	rm -rf "$(APP)"
	open "$(DEST)"

# Compiles the phone app for an iPhone without signing it: a check, not
# something to install.
phone: project
	$(PHONE) -configuration Debug -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build

# Onto an iPhone that is plugged in or on this network. DEVICE is its name or
# identifier, from `xcrun devicectl list devices`. The first signed build
# registers the app's identifier with the Apple developer team, and building
# for the phone itself registers the phone, which a paid team's profile needs.
PHONE_UDID = $(shell xcrun devicectl device info details --device "$(DEVICE)" 2>/dev/null | awk 'tolower($$0) ~ / udid:/ {print $$3; exit}')
phone-install: project
	$(PHONE) -configuration Release -destination 'platform=iOS,id=$(PHONE_UDID)' DEVELOPMENT_TEAM=$(TEAM) -allowProvisioningUpdates -allowProvisioningDeviceRegistration build
	xcrun devicectl device install app --device "$(DEVICE)" "$(PHONE_APP)"

# Archives the phone app and uploads it to App Store Connect for TestFlight.
# The app must already exist there, with the identifier com.mathetic.OmiRelay.
testflight: project
	$(PHONE) -configuration Release -destination 'generic/platform=iOS' -archivePath $(ARCHIVE) DEVELOPMENT_TEAM=$(TEAM) -allowProvisioningUpdates archive
	xcodebuild -exportArchive -archivePath $(ARCHIVE) -exportOptionsPlist Phone/ExportOptions.plist -exportPath $(BUILD)/OmiRelay-export -allowProvisioningUpdates

# Creates the mailbox's tables and deploys its function to the Supabase
# project this folder is linked to (`supabase link --project-ref …`).
mailbox:
	supabase db push
	supabase functions deploy mailbox --no-verify-jwt --use-api

uninstall:
	-pkill -x "Engelbart Recorder"
	rm -rf "$(DEST)"

clean:
	rm -rf $(BUILD) Core/.build OmiImport.xcodeproj
