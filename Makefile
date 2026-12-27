NAME := RyukSign
PLATFORM := iphoneos
SCHEMES := RyukSign
TMP := $(TMPDIR)/$(NAME)
STAGE := $(TMP)/stage
APP := $(TMP)/Build/Products/Release-$(PLATFORM)
REVISION ?= 0
XCODEBUILD_EXTRA_FLAGS ?=
export REVISION

.PHONY: all clean maccatalyst $(SCHEMES)

all: $(SCHEMES)

clean:
	rm -rf $(TMP)
	rm -rf packages
	rm -rf Payload

$(SCHEMES) maccatalyst: validate-revision
.PHONY: validate-revision
validate-revision:
	@case "$$REVISION" in ''|0?*|*[!0-9]*) echo "REVISION must be 0 or a positive decimal integer" >&2; exit 1;; esac

$(SCHEMES):
	xcodebuild \
	    -project RyukSign.xcodeproj \
	    -scheme "$@" \
	    -configuration Release \
	    -arch arm64 \
	    -sdk $(PLATFORM) \
	    -derivedDataPath $(TMP) \
	    -skipPackagePluginValidation \
	    CODE_SIGNING_ALLOWED=NO \
	    ALWAYS_EMBED_SWIFT_STANDARD_LIBRARIES=NO \
	    SUPPORTS_MACCATALYST=NO \
	    COMPILER_INDEX_STORE_ENABLE=NO \
	    DEBUG_INFORMATION_FORMAT=dwarf \
	    $(XCODEBUILD_EXTRA_FLAGS)

	rm -rf Payload
	rm -rf $(STAGE)/
	mkdir -p $(STAGE)/Payload

	mv "$(APP)/$@.app" "$(STAGE)/Payload/$@.app"
	plutil -insert RyukSignRevision -string "$$REVISION" "$(STAGE)/Payload/$@.app/Info.plist"

	chmod -R 0755 "$(STAGE)/Payload/$@.app"
	codesign --force --sign - --timestamp=none "$(STAGE)/Payload/$@.app"

	rm -rf "$(STAGE)/Payload/$@.app/_CodeSignature"
	ln -sf "$(STAGE)/Payload" Payload
	
	mkdir -p packages
	zip -r9 "packages/$@.ipa" Payload

maccatalyst:
	xcodebuild \
	    -project RyukSign.xcodeproj \
	    -scheme $(NAME) \
	    -configuration Release \
	    -destination "generic/platform=macOS,variant=Mac Catalyst" \
	    -derivedDataPath $(TMP)/maccatalyst \
	    -skipPackagePluginValidation \
	    CODE_SIGNING_ALLOWED=NO

	rm -rf $(STAGE)/Catalyst
	mkdir -p $(STAGE)/Catalyst
	cp -R "$(TMP)/maccatalyst/Build/Products/Release-maccatalyst/$(NAME).app" "$(STAGE)/Catalyst/"
	plutil -insert RyukSignRevision -string "$$REVISION" "$(STAGE)/Catalyst/$(NAME).app/Contents/Info.plist"
	codesign --force --deep --sign - --timestamp=none \
	    --entitlements "RyukSign/Supporting Files/RyukSign-Catalyst.entitlements" \
	    "$(STAGE)/Catalyst/$(NAME).app"

	mkdir -p packages
	ditto -c -k --sequesterRsrc --keepParent "$(STAGE)/Catalyst/$(NAME).app" "packages/$(NAME)_Catalyst.zip"
