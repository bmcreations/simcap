# simcap: the iOS simulator and iPhone helper loupe runs from .build/simcap.
# xcrun swiftc, not the swiftc on PATH, which does not match the SDK.
# CoreDeviceMediaStreamSupport, which -phone-wifi negotiates through, ships
# nested inside CoreDevice.framework.
CDMS_DIR := /Library/Developer/PrivateFrameworks/CoreDevice.framework/Versions/A/Frameworks

# CoreDevice is one copy for the whole Mac, installed by an Xcode's first
# launch, so what simcap links against is that copy, whichever Xcode
# xcode-select picks. Xcode 27's lists simulators (the `simulators` device
# class) and adds the pasteboard, hinge, vendor-defined HID and lit-display
# APIs; Xcode 26's (518.33 with 26.6) has none of them, and a build that
# names them fails to link. COREDEVICE_27 is 1 when the installed copy
# exports the simulators class, and 0 compiles those features out: each
# answers an error saying it needs Xcode 27, and input goes through the
# legacy client. `make simcap COREDEVICE_27=0` builds the older form here.
COREDEVICE_BIN := /Library/Developer/PrivateFrameworks/CoreDevice.framework/CoreDevice
ifndef COREDEVICE_27
COREDEVICE_27 := $(shell xcrun nm -gU $(COREDEVICE_BIN) 2>/dev/null | grep -qF '_$$s10CoreDevice0B15VisibilityClassO10simulatorsyA2CmFWC' && echo 1 || echo 0)
endif
CD_FLAGS := $(if $(filter 1,$(COREDEVICE_27)),-D COREDEVICE_27)

SRC :=main.swift input.swift ax.swift hub.swift orientation.swift hinge.swift pasteboard.swift displays.swift devices.swift \
	encoder.swift phone.swift phoneinput.swift phoneax.swift wifi.swift rtp.swift hostpasteboard.swift panels.swift sps.swift budget.swift occlusion.swift banner.swift idle.swift shot.swift

.PHONY: simcap clean test

# Signed by TEAM when given, so TCC's camera grant for a phone's screen
# capture survives a rebuild (sign.sh).
simcap:
	@echo "simcap: COREDEVICE_27=$(COREDEVICE_27)"
	mkdir -p .build/coredevice
	xcrun swiftc -emit-module -enable-library-evolution -parse-as-library $(CD_FLAGS) -module-name CoreDeviceUtilities \
		coredevice/CoreDeviceUtilities.swift -o .build/coredevice/CoreDeviceUtilities.swiftmodule
	xcrun swiftc -emit-module -enable-library-evolution -parse-as-library $(CD_FLAGS) -module-name CoreDevice \
		-I .build/coredevice coredevice/CoreDevice.swift -o .build/coredevice/CoreDevice.swiftmodule
	xcrun swiftc -emit-module -enable-library-evolution -parse-as-library $(CD_FLAGS) -module-name CoreDeviceMediaStreamSupport \
		-I .build/coredevice coredevice/CoreDeviceMediaStreamSupport.swift \
		-o .build/coredevice/CoreDeviceMediaStreamSupport.swiftmodule
	xcrun swiftc -O $(CD_FLAGS) -I .build/coredevice $(SRC) -o .build/simcap \
		-framework VideoToolbox -framework CoreMedia -framework AppKit -framework CoreVideo -framework IOSurface -framework AVFoundation -framework CoreMediaIO -lz \
		-F /Library/Developer/PrivateFrameworks -F $(CDMS_DIR) \
		-Xlinker -weak_framework -Xlinker CoreDevice -Xlinker -weak_framework -Xlinker CoreDeviceUtilities \
		-Xlinker -weak_framework -Xlinker CoreDeviceMediaStreamSupport \
		-Xlinker -rpath -Xlinker /Library/Developer/PrivateFrameworks -Xlinker -rpath -Xlinker $(CDMS_DIR) \
		-Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker res/Info.plist
	@if [ -n "$(TEAM)" ]; then ./sign.sh $(TEAM) .build/simcap; \
	else echo "simcap: signed ad hoc; each rebuild asks for the phone's camera again (make simcap TEAM=<team id> keeps the grant)"; fi

# simcap-bridge: the Rust helper that reads a cabled iPhone's accessibility
# tree over its own CoreDevice tunnel, since CoreDevice refuses its
# remoteAXService to simcap. Built with cargo into .build/simcap-bridge, beside
# simcap, where loupe looks for it. Needs Rust; simulator use does not, so this
# is a separate target the simcap build does not depend on.
#
# Ad hoc signed here. Shipping in a notarized dmg needs it signed with the
# hardened runtime under TEAM (its own identifier, not simcap's) -- not wired
# yet.
.PHONY: bridge
bridge:
	cargo build --release --manifest-path bridge/Cargo.toml
	mkdir -p .build
	cp bridge/target/release/simcap-bridge .build/simcap-bridge

# test: the Wi-Fi depacketiser (rtp.swift) against RTP streams the tests
# build, no phone needed, and a foldable's surface choice (panels.swift).
test:
	mkdir -p .build
	xcrun swiftc -parse-as-library rtp.swift tests/rtp_tests.swift -o .build/rtp_tests
	.build/rtp_tests
	xcrun swiftc -parse-as-library panels.swift tests/panels_tests.swift -o .build/panels_tests
	.build/panels_tests
	xcrun swiftc -parse-as-library sps.swift tests/sps_tests.swift -o .build/sps_tests
	.build/sps_tests
	xcrun swiftc -parse-as-library budget.swift tests/budget_tests.swift -o .build/budget_tests
	.build/budget_tests
	xcrun swiftc -parse-as-library occlusion.swift tests/occlusion_tests.swift -o .build/occlusion_tests
	.build/occlusion_tests
	xcrun swiftc -parse-as-library banner.swift tests/banner_tests.swift -o .build/banner_tests
	.build/banner_tests
	xcrun swiftc -parse-as-library idle.swift tests/idle_tests.swift -o .build/idle_tests
	.build/idle_tests
	xcrun swiftc -O -parse-as-library shot.swift tests/shot_tests.swift -framework CoreGraphics -framework ImageIO -lz -o .build/shot_tests
	.build/shot_tests

clean:
	rm -rf .build
