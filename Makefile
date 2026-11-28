# UA25-Native — build on macOS 11+ with the Xcode command line tools.
#   make            build everything (universal arm64 + x86_64)
#   make test       run the host-side unit tests
#   sudo make install / sudo make uninstall
ARCHS    ?= -arch arm64 -arch x86_64
MINOS    ?= -mmacosx-version-min=11.0
CXX      ?= clang++
CXXFLAGS ?= -O2 -g
CXXFLAGS += -std=c++17 -Wall -Wextra -Wno-unused-parameter -Wno-four-char-constants $(ARCHS) $(MINOS) -Icommon
OBJCFLAGS = -fobjc-arc
FW_USB    = -framework Foundation -framework IOKit -framework IOUSBHost -framework CoreFoundation
SIGN     ?= -        # ad-hoc; or "Developer ID Application: ..." / "Apple Development: ..."

BUILD = build
HAL   = $(BUILD)/UA25.driver
MIDI  = $(BUILD)/UA25MIDI.plugin
TOOLS = $(BUILD)/ua25tool $(BUILD)/ua25ctl
APP   = $(BUILD)/UA25Settings.app
# a local photo icon (scripts/make_photo_icon.py, git-ignored) wins over the drawn one
ICNS  = $(if $(wildcard app/icon/AppIcon.local.icns),app/icon/AppIcon.local.icns,app/icon/AppIcon.icns)

COMMON_SRC = common/UA25USB.mm
COMMON_HDR = common/UA25USB.h common/ua25_core.h

all: $(HAL) $(MIDI) $(TOOLS) $(APP)

$(BUILD):
	mkdir -p $(BUILD)

$(HAL): hal/UA25HAL.mm hal/Info.plist $(COMMON_SRC) $(COMMON_HDR) | $(BUILD)
	mkdir -p $@/Contents/MacOS
	cp hal/Info.plist $@/Contents/Info.plist
	$(CXX) $(CXXFLAGS) $(OBJCFLAGS) -bundle -o $@/Contents/MacOS/UA25 hal/UA25HAL.mm $(COMMON_SRC) $(FW_USB) -framework CoreAudio
	codesign --force --sign "$(strip $(SIGN))" --timestamp=none $@

$(MIDI): midi/UA25MIDI.mm midi/Info.plist $(COMMON_SRC) $(COMMON_HDR) | $(BUILD)
	mkdir -p $@/Contents/MacOS
	cp midi/Info.plist $@/Contents/Info.plist
	$(CXX) $(CXXFLAGS) $(OBJCFLAGS) -bundle -o $@/Contents/MacOS/UA25MIDI midi/UA25MIDI.mm $(COMMON_SRC) $(FW_USB) -framework CoreMIDI
	codesign --force --sign "$(strip $(SIGN))" --timestamp=none $@

$(BUILD)/ua25tool: tool/ua25tool.mm $(COMMON_SRC) $(COMMON_HDR) | $(BUILD)
	$(CXX) $(CXXFLAGS) $(OBJCFLAGS) -o $@ tool/ua25tool.mm $(COMMON_SRC) $(FW_USB)
	codesign --force --sign "$(strip $(SIGN))" --timestamp=none $@

$(BUILD)/ua25ctl: ctl/ua25ctl.cpp common/ua25_core.h | $(BUILD)
	$(CXX) $(CXXFLAGS) -o $@ ctl/ua25ctl.cpp -framework CoreAudio -framework CoreFoundation
	codesign --force --sign "$(strip $(SIGN))" --timestamp=none $@

$(APP): app/UA25Settings.mm app/Info.plist $(ICNS) common/ua25_core.h | $(BUILD)
	mkdir -p $@/Contents/MacOS $@/Contents/Resources
	cp app/Info.plist $@/Contents/Info.plist
	cp $(ICNS) $@/Contents/Resources/AppIcon.icns
	$(CXX) $(CXXFLAGS) $(OBJCFLAGS) -o $@/Contents/MacOS/UA25Settings app/UA25Settings.mm -framework Cocoa -framework CoreAudio
	codesign --force --sign "$(strip $(SIGN))" --timestamp=none $@

test: | $(BUILD)
	$(CXX) -std=c++17 -O1 -Wall -Icommon tests/core_tests.cpp -o $(BUILD)/core_tests && $(BUILD)/core_tests

install: all
	./scripts/install.sh

uninstall:
	./scripts/uninstall.sh

pkg: all
	./pkg/build-pkg.sh

clean:
	rm -rf $(BUILD)

.PHONY: all test install uninstall pkg clean
