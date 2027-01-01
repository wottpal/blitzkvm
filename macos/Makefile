# Native macOS app: Swift/AppKit shell + Go engine helper (one per device).
#
#   make app        build "build/BlitzKVM.app" (arm64)
#   make test       Swift unit tests
#   make icon       compile the Icon Composer source and standalone fallback
#   make firmware   bundle the firmware builds JetKVM Setup installs
#   make licenses   assemble the licenses the app shows (BlitzKVM › Licenses…)
#   make remote     build the remote side of approvals that JetKVM Setup installs
#   make selftest   end-to-end run against the in-repo emulator
#   make selftest-stalls   the picture survives link stalls and hidden windows
#   make selftest-fullscreen  a full-screen window fills its screen again after the screens slept
#   make selftest-refresh  still refreshes follow typing pauses (fork firmware D13)
#   make selftest-audio    the device's audio plays (Opus, PCMU) and is turned on once
#   make selftest-roaming  a window moves between a device's addresses as they answer
#   make selftest-update   an update installs from a signed appcast; a changed archive doesn't
#   make run DEVICE=jetkvm.local
#   make install    copy the app to /Applications
#   make notarize   notarize (Xcode account) and staple, for use on other Macs
#   make release NOTES=/tmp/notes.md   notarize HEAD and publish it for the updater
#
# Prefer the installed app's team when the keychain has several Developer
# IDs. Switching teams invalidates Accessibility even with the same bundle ID.
# Ad-hoc ("-") when there is none. Override with SIGN_IDENTITY=...

DEVELOPER_DIR ?= $(shell test -d /Applications/Xcode.app && echo /Applications/Xcode.app/Contents/Developer || xcode-select -p)
export DEVELOPER_DIR
INSTALLED_TEAM := $(shell codesign -dv /Applications/BlitzKVM.app 2>&1 | sed -n 's/^TeamIdentifier=\([A-Z0-9]\{10\}\)$$/\1/p')
DEVELOPER_ID := $(shell security find-identity -v -p codesigning 2>/dev/null | sed -n 's/^.*"\(Developer ID Application: .*\)"$$/\1/p' | \
    awk -v team="$(INSTALLED_TEAM)" 'NR == 1 { chosen = $$0 } team && index($$0, "(" team ")") { chosen = $$0; exit } END { print chosen }')
SIGN_IDENTITY ?= $(if $(DEVELOPER_ID),$(DEVELOPER_ID),-)
SIGN_FLAGS ?= $(if $(filter -,$(SIGN_IDENTITY)),,--options runtime --timestamp)
# The signing identity's team, for notarization.
TEAM_ID ?= $(shell echo '$(SIGN_IDENTITY)' | sed -n 's/.*(\([A-Z0-9]\{10\}\))$$/\1/p')
# Every signed build is also copied here (empty to skip).
COPY_TO ?= $(HOME)/Downloads
define copy_signed
	@if [ "$(SIGN_IDENTITY)" != "-" ] && [ -n "$(COPY_TO)" ]; then \
		rm -rf "$(COPY_TO)/BlitzKVM.app" && ditto "$(APP)" "$(COPY_TO)/BlitzKVM.app" && \
		echo "copied to $(COPY_TO)/BlitzKVM.app"; \
	fi
endef
APP := build/BlitzKVM.app
# Sparkle's helpers, signed inside-out with the app's identity.
SPARKLE := $(APP)/Contents/Frameworks/Sparkle.framework/Versions/B
BUILD_NUMBER := $(shell git -C .. rev-list --count HEAD 2>/dev/null || echo 0)
EMULATOR_ADDR ?= 127.0.0.1:18080
# The firmware builds JetKVM Setup installs, pinned by Support/Firmware.json:
# the BlitzKVM build is the fork's (github.com/wottpal/kvm)
# bin/jetkvm_app; JetKVM's own release is downloaded once at build time.
FORK_BINARY ?= $(abspath ../../kvm/bin/jetkvm_app)

.PHONY: app engine swift icon firmware licenses remote release test selftest selftest-agents selftest-extras selftest-stalls selftest-fullscreen selftest-refresh selftest-audio selftest-roaming selftest-update run install notarize clean

engine:
	cd .. && GOARCH=arm64 go build -trimpath -ldflags "-s -w" -o macos/build/blitzkvm-engine ./cmd/blitzkvm-engine

swift:
	swift build -c release --arch arm64

icon:
	sh scripts/make-icon.sh

firmware:
	sh scripts/bundle-firmware.sh "$(FORK_BINARY)" Support/Firmware.json build/firmware

licenses: engine swift
	bash scripts/licenses.sh Support/Firmware.json build/licenses/Licenses.txt

# The remote side of approvals, which JetKVM Setup installs on the remote
# Mac: ../remote's own build (blitzkvm-remote for arm64, pam_blitzkvm.so,
# the launchd plists, install.sh and uninstall.sh), signed with the app's
# identity (hardened runtime; the binary as xyz.scio.blitzkvm.remote, which
# its daemon requires of its agent). Left out, with a warning, while
# ../remote doesn't build, so the app still does.
REMOTE_FILES := blitzkvm-remote pam_blitzkvm.so xyz.scio.blitzkvm.remote.plist xyz.scio.blitzkvm.remote.agent.plist install.sh uninstall.sh
.PHONY: check-release-bundle
check-release-bundle:
	@bash scripts/check-release-bundle.sh "$(APP)" $(REMOTE_FILES)

remote:
	@rm -rf build/remote
	@if [ -f ../remote/Makefile ] && $(MAKE) -C ../remote SIGN_IDENTITY="$(SIGN_IDENTITY)" SIGN_FLAGS="$(SIGN_FLAGS)" \
		&& (cd ../remote/build && test -z "$$(for f in $(REMOTE_FILES); do test -f $$f || echo $$f; done)"); then \
		mkdir -p build/remote && for f in $(REMOTE_FILES); do cp "../remote/build/$$f" build/remote/; done; \
		codesign --verify --strict build/remote/blitzkvm-remote build/remote/pam_blitzkvm.so && echo "bundling the remote side of approvals"; \
	else \
		echo "warning: ../remote didn't build: the app won't be able to install approvals on a remote Mac" >&2; \
	fi

app: engine swift icon firmware licenses remote
	rm -rf "$(APP)"
	mkdir -p "$(APP)/Contents/MacOS" "$(APP)/Contents/Helpers" "$(APP)/Contents/Resources" "$(APP)/Contents/Frameworks"
	cp "$$(swift build -c release --arch arm64 --show-bin-path)/BlitzKVM" "$(APP)/Contents/MacOS/BlitzKVM"
	install_name_tool -add_rpath @executable_path/../Frameworks "$(APP)/Contents/MacOS/BlitzKVM"
	ditto "$$(swift build -c release --arch arm64 --show-bin-path)/Sparkle.framework" "$(APP)/Contents/Frameworks/Sparkle.framework"
	# Not sandboxed: Sparkle's XPC services are unused.
	rm -rf "$(SPARKLE)/XPCServices"
	cp build/blitzkvm-engine "$(APP)/Contents/Helpers/blitzkvm-engine"
	sed "s/@BUILD@/$(BUILD_NUMBER)/" Support/Info.plist.in > "$(APP)/Contents/Info.plist"
	cp Support/AppIcon.icns "$(APP)/Contents/Resources/AppIcon.icns"
	cp build/icon/Assets.car "$(APP)/Contents/Resources/Assets.car"
	mkdir -p "$(APP)/Contents/Resources/Firmware"
	cp build/firmware/Firmware.json build/firmware/*.xz "$(APP)/Contents/Resources/Firmware/"
	cp build/licenses/Licenses.txt "$(APP)/Contents/Resources/Licenses.txt"
	cp Support/InstallGuard.sh "$(APP)/Contents/Resources/InstallGuard.sh"
	if [ -d build/remote ]; then ditto build/remote "$(APP)/Contents/Resources/Remote"; fi
	codesign --force $(SIGN_FLAGS) --sign "$(SIGN_IDENTITY)" --identifier xyz.scio.blitzkvm.engine "$(APP)/Contents/Helpers/blitzkvm-engine"
	codesign --force $(SIGN_FLAGS) --sign "$(SIGN_IDENTITY)" "$(SPARKLE)/Autoupdate"
	codesign --force $(SIGN_FLAGS) --sign "$(SIGN_IDENTITY)" "$(SPARKLE)/Updater.app"
	codesign --force $(SIGN_FLAGS) --sign "$(SIGN_IDENTITY)" "$(APP)/Contents/Frameworks/Sparkle.framework"
	codesign --force $(SIGN_FLAGS) --sign "$(SIGN_IDENTITY)" --identifier xyz.scio.blitzkvm "$(APP)"
	codesign --verify --strict --deep "$(APP)"
	@echo "built $(APP), signed by $(SIGN_IDENTITY)"
	$(copy_signed)

test:
	swift test

# Starts the emulator, runs the app's self-test (synthetic keyboard and mouse
# input, an engine crash and recovery) and fails unless frames were decoded
# and presented and the emulator received the input.
selftest: app
	cd .. && go build -o macos/build/emulator-serve ./test/emulator-serve
	./build/emulator-serve serve --listen $(EMULATOR_ADDR) --width 1280 --height 720 --fps 30 --log-inputs > build/emulator-inputs.jsonl & echo $$! > build/emulator.pid; \
	sleep 1; \
	"$(APP)/Contents/MacOS/BlitzKVM" --device $(EMULATOR_ADDR) --selftest 8 --crash-engine-after 4 --inject-input --h264 --snapshot "$(CURDIR)/build/selftest.png"; status=$$?; \
	kill $$(cat build/emulator.pid); rm -f build/emulator.pid; \
	test $$status -eq 0 || exit $$status; \
	grep -q '"Type":"hidrpc.Keypress","Data":"{Key:4 Press:true}"' build/emulator-inputs.jsonl || { echo "key A not received"; exit 1; }; \
	grep -q '"Data":"{Key:225 Press:true}"' build/emulator-inputs.jsonl || { echo "Shift not received"; exit 1; }; \
	keys=$$(sed -n 's/.*"Data":"{Key:\([0-9]*\) Press:\([tf]\)[a-z]*}".*/\1\2/p' build/emulator-inputs.jsonl | paste -sd ' ' -); \
	case "$$keys" in *"227t 43t 43f 225t 43t 43f 225f 227f"*) ;; *) echo "expected ⌘Tab and ⇧⌘Tab, received $$keys"; exit 1;; esac; \
	grep -q '"Type":"hidrpc.Pointer","Data":"{X:16384 Y:16384 Buttons:1}"' build/emulator-inputs.jsonl || { echo "click not received"; exit 1; }; \
	test "$$(grep -Ec '"Type":"(rpc.wheelReport|hidrpc.Wheel)"' build/emulator-inputs.jsonl)" = 1 && \
		grep -Eq '"Data":"(wheelY=1 wheelX=0|\{Y:1 X:0\})"' build/emulator-inputs.jsonl || { echo "expected one vertical wheel notch and no momentum"; exit 1; }; \
	if command -v ffmpeg >/dev/null; then \
		ffmpeg -v error -y -f lavfi -i testsrc2=size=1920x1080:rate=30 -t 4 -pix_fmt yuv420p -c:v libx265 -x265-params bframes=0:keyint=15:log-level=error \
			-bsf:v hevc_metadata=aud=insert -f hevc build/selftest.h265 || exit 1; \
		./build/emulator-serve serve --listen $(EMULATOR_ADDR) --width 1920 --height 1080 --fps 30 --replay-h265 build/selftest.h265 > /dev/null 2>&1 & pid=$$!; \
		sleep 1; \
		"$(APP)/Contents/MacOS/BlitzKVM" --device $(EMULATOR_ADDR) --selftest 4 --view-only > build/selftest-h265.json; status=$$?; \
		kill $$pid; \
		test $$status -eq 0 && grep -q '"codec" : "H.265"' build/selftest-h265.json || { cat build/selftest-h265.json; echo "H.265 decode failed"; exit 1; }; \
	else echo "ffmpeg not installed: H.265 pass skipped"; fi; \
	echo "selftest passed: video (H.264 live pattern, H.265 clip), keyboard and pointer input, and engine recovery verified"

# Agent access end to end: tokens, the Keychain and the MCP bridge against
# emulated JetKVMs, in a folder and with Keychain items of its own.
selftest-agents: engine
	cd .. && go build -o macos/build/emulator-serve ./test/emulator-serve
	@dir=$$(mktemp -d) && BLITZKVM_FOLDER="$$dir" BLITZKVM_ENGINE="$(CURDIR)/build/blitzkvm-engine" \
		BLITZKVM_EMULATOR="$(CURDIR)/build/emulator-serve" swift test --filter AgentsServiceTests; status=$$?; rm -rf "$$dir"; exit $$status

# The picture must never stand still while frames arrive. Against an
# emulator with the patched firmware's keyframe policy (one a minute, or on
# request): 400 ms link stalls whose frames then arrive in a burst, and a
# window hidden for 2 s and shown again. Each may freeze the picture only
# about as long as the stall itself.
selftest-stalls: app
	cd .. && go build -o macos/build/emulator-serve ./test/emulator-serve
	@for run in stalls hide; do \
		./build/emulator-serve serve --listen $(EMULATOR_ADDR) --width 1920 --height 1080 --fps 60 --gop 3600 --keyframe-on-request \
			$$([ $$run = stalls ] && echo --hold-every 3s --hold-for 400ms --rate 200e6) > /dev/null 2>&1 & pid=$$!; \
		sleep 1; \
		"$(APP)/Contents/MacOS/BlitzKVM" --device $(EMULATOR_ADDR) --selftest 12 --view-only --h264 \
			$$([ $$run = stalls ] && echo --max-freeze-ms 700 || echo --hide-after 4 --max-freeze-ms 1000) > build/selftest-$$run.json; status=$$?; \
		kill $$pid; \
		test $$status -eq 0 || { cat build/selftest-$$run.json; echo "selftest-stalls ($$run) failed"; exit 1; }; \
	done
	@echo "selftest-stalls passed: no freeze beyond a link stall, and the picture resumes when the window is shown"

# A full-screen Match Window through a closed MacBook's night: the screens
# go off, macOS shrinks the window onto its placeholder display, the screens
# come back. The window must fill the screen again (it stayed small until
# full screen was left and entered again), and the remote display must keep
# its mode through all of it. Takes over the screen for about 20 s.
selftest-fullscreen: app
	cd .. && go build -o macos/build/emulator-serve ./test/emulator-serve
	@./build/emulator-serve serve --listen $(EMULATOR_ADDR) --width 1920 --height 1080 --fps 30 > /dev/null 2>&1 & pid=$$!; \
	sleep 1; \
	"$(APP)/Contents/MacOS/BlitzKVM" --device $(EMULATOR_ADDR) --selftest 17 --h264 --scale matchWindow --full-screen \
		--shrink-full-screen-after 6 > build/selftest-fullscreen.json; status=$$?; \
	kill $$pid; \
	test $$status -eq 0 || { cat build/selftest-fullscreen.json; echo "selftest-fullscreen failed"; exit 1; }
	@echo "selftest-fullscreen passed: the window filled its screen again after the screens slept, and the remote display kept its mode"

# Client-driven still refresh (fork firmware D13). Against an emulator that
# offers refreshRegions and shows a still picture that typing changes, with
# the fork's keyframe policy: the app turns the device's own refresh off,
# asks for a region refresh after each typing pause (none while typing) and
# for a full refresh after a long pause, and the emulator accepts each. A
# view-only window leaves refreshes to the device.
selftest-refresh: app
	cd .. && go build -o macos/build/emulator-serve ./test/emulator-serve
	@for run in typing view-only; do \
		./build/emulator-serve serve --listen $(EMULATOR_ADDR) --width 1280 --height 720 --fps 30 --gop 3600 --keyframe-on-request \
			--refresh-regions --still-screen --log-inputs > build/emulator-refresh-$$run.jsonl & pid=$$!; \
		sleep 1; \
		"$(APP)/Contents/MacOS/BlitzKVM" --device $(EMULATOR_ADDR) --h264 \
			$$([ $$run = typing ] && echo --selftest 15 --type-pauses || echo --selftest 6 --view-only) > build/selftest-refresh-$$run.json; status=$$?; \
		kill $$pid; \
		test $$status -eq 0 || { cat build/selftest-refresh-$$run.json; echo "selftest-refresh ($$run) failed"; exit 1; }; \
	done; \
	log=build/emulator-refresh-typing.jsonl; \
	grep -q '"Type":"rpc.setVideoEncoderParams".*AutoRefresh:false' $$log || { echo "the device's own refresh was not turned off"; exit 1; }; \
	grep '"Type":"rpc.refreshRegions"' $$log | grep -qv 'rects=\[\]' || { echo "the emulator received no region refresh"; exit 1; }; \
	grep -q '"Type":"rpc.refreshRegions","Data":"rects=\[\]' $$log || { echo "the emulator received no full refresh"; exit 1; }; \
	! grep -q 'rpc.refreshRegions\|AutoRefresh:false' build/emulator-refresh-view-only.jsonl || { echo "a view-only window changed who refreshes"; exit 1; }
	@echo "selftest-refresh passed: region refreshes after typing pauses, none while typing, a full refresh after a long pause; view-only leaves it to the device"

# The device's audio, against the emulator's tone, played at zero volume:
# fork firmware's Opus in a window that may change settings, which turns the
# device's audio on (off by default) once and reconnects for it; stock
# firmware's PCMU in a view-only window, which plays it without touching the
# setting; and a view-only window on a device whose audio is off: none.
selftest-audio: app
	cd .. && go build -o macos/build/emulator-serve ./test/emulator-serve
	@for run in opus pcmu none; do \
		case $$run in \
			opus) emulator="--opus-audio"; app="--expect-audio opus";; \
			pcmu) emulator="--audio-enabled"; app="--view-only --expect-audio pcmu";; \
			none) emulator=""; app="--view-only --expect-audio none";; \
		esac; \
		./build/emulator-serve serve --listen $(EMULATOR_ADDR) --audio-tone $$emulator --log-inputs > build/emulator-audio-$$run.jsonl & pid=$$!; \
		sleep 1; \
		"$(APP)/Contents/MacOS/BlitzKVM" --device $(EMULATOR_ADDR) --h264 --selftest 8 $$app > build/selftest-audio-$$run.json; status=$$?; \
		kill $$pid; \
		test $$status -eq 0 || { cat build/selftest-audio-$$run.json; echo "selftest-audio ($$run) failed"; exit 1; }; \
	done; \
	test $$(grep -c '"Type":"rpc.setAudioConfig","Data":"enabled=true"' build/emulator-audio-opus.jsonl) -eq 1 || { echo "the device's audio was not turned on exactly once"; exit 1; }; \
	! grep -q 'rpc.setAudioConfig' build/emulator-audio-pcmu.jsonl build/emulator-audio-none.jsonl || { echo "a view-only window changed the device's audio"; exit 1; }
	@echo "selftest-audio passed: Opus and PCMU decoded and played, the device's audio turned on once, view-only left it alone"

# Roaming between a device's addresses: the emulator (one device ID) at two
# addresses, standing in for the LAN address and the tailnet name. The
# preferred one is down at first: the window starts there and moves to the
# other, moves back once the preferred one answers (home again), and away
# once it stops answering (the lid closed, opened elsewhere). Loopback-only
# candidates: otherwise the video pairs with this Mac's LAN address, and a
# picture already on the LAN never moves.
ROAM_PREFERRED ?= 127.0.0.1:18091
ROAM_OTHER ?= 127.0.0.1:18092
selftest-roaming: app
	cd .. && go build -o macos/build/emulator-serve ./test/emulator-serve
	./build/emulator-serve serve --listen $(ROAM_OTHER) --width 1280 --height 720 --fps 30 --ice-loopback-only > /dev/null 2>&1 & other=$$!; \
	( sleep 8; ./build/emulator-serve serve --listen $(ROAM_PREFERRED) --width 1280 --height 720 --fps 30 --ice-loopback-only > /dev/null 2>&1 & preferred=$$!; \
		sleep 22; kill $$preferred ) & \
	sleep 1; \
	"$(APP)/Contents/MacOS/BlitzKVM" --device $(ROAM_PREFERRED),$(ROAM_OTHER) --selftest 42 --view-only --h264 > build/selftest-roaming.json; status=$$?; \
	kill $$other; wait; \
	test $$status -eq 0 && grep -q '"addresses" : "$(ROAM_PREFERRED) > $(ROAM_OTHER) > $(ROAM_PREFERRED) > $(ROAM_OTHER)"' build/selftest-roaming.json \
		&& grep -q '"phase" : "connected"' build/selftest-roaming.json || { cat build/selftest-roaming.json; echo "selftest-roaming failed"; exit 1; }
	@echo "selftest-roaming passed: the window moved to the address that answered, back to the preferred one once it answered, and away once it stopped"

install: app
	rm -rf "/Applications/BlitzKVM.app"
	ditto "$(APP)" "/Applications/BlitzKVM.app"
	@echo "installed /Applications/BlitzKVM.app"

# Notarizes with the Apple ID signed into Xcode (Settings → Accounts; no
# app-specific password), staples, and leaves build/BlitzKVM.zip to
# hand out (also copied to COPY_TO). See scripts/notarize.sh.
notarize: app
ifneq ($(filter release,$(MAKECMDGOALS)),)
ifeq ($(filter /%,$(firstword $(NOTES))),)
$(error release needs an absolute path, e.g. NOTES=/tmp/notes.md)
endif
	sh scripts/release.sh --check "$(NOTES)"
endif
	@test "$(SIGN_IDENTITY)" != "-" || { echo "notarize needs a Developer ID Application identity" >&2; exit 2; }
	scripts/notarize.sh "$(APP)" "$(TEAM_ID)" build/notarized
	rm -rf "$(APP)"
	ditto "build/notarized/BlitzKVM.app" "$(APP)"
	rm -f build/BlitzKVM.zip
	ditto -c -k --keepParent "$(APP)" build/BlitzKVM.zip
	$(copy_signed)
	@if [ -n "$(COPY_TO)" ]; then cp build/BlitzKVM.zip "$(COPY_TO)/BlitzKVM.zip" && echo "copied to $(COPY_TO)/BlitzKVM.zip"; fi
	@echo "notarized: build/BlitzKVM.zip"

# The updater end to end (scripts/update-test.sh). Maintainers only: it signs
# the test appcast with the update key from the login keychain.
selftest-update: app
	cd .. && go build -o macos/build/emulator-serve ./test/emulator-serve
	@./build/emulator-serve serve --listen $(EMULATOR_ADDR) > build/emulator-update.log 2>&1 & pid=$$!; \
	sleep 1; \
	bash scripts/update-test.sh $(EMULATOR_ADDR) "$(SIGN_IDENTITY)"; status=$$?; \
	kill $$pid; exit $$status

# Notarizes HEAD and publishes it as the latest GitHub release with a signed
# appcast, which installed apps pick up (scripts/release.sh).
release: notarize
	sh scripts/release.sh "$(NOTES)"

# Virtual media, serial console and address probing through the app, over
# http and over https (self-signed device CA, pinned on first use).
selftest-extras: app
	cd .. && go build -o macos/build/emulator-serve ./test/emulator-serve
	@for scheme in http https; do \
		port=$$([ $$scheme = https ] && echo 18443 || echo 18081); \
		./build/emulator-serve serve --listen 127.0.0.1:$$port $$([ $$scheme = https ] && echo --tls) --log-inputs > build/emulator-extras.jsonl & pid=$$!; \
		sleep 1; \
		"$(APP)/Contents/MacOS/BlitzKVM" --device $$scheme://127.0.0.1:$$port --selftest 15 --exercise-extras --view-only --h264 > build/selftest-extras-$$scheme.json; status=$$?; \
		kill $$pid; \
		cat build/selftest-extras-$$scheme.json; \
		test $$status -eq 0 || { echo "selftest-extras ($$scheme) failed"; exit 1; }; \
		grep -q '"Type":"serial.tx","Data":"selftest-serial\\r"' build/emulator-extras.jsonl || { echo "serial input not received ($$scheme)"; exit 1; }; \
	done
	@echo "selftest-extras passed: virtual media, serial console and probing over http and https"

run: app
	"$(APP)/Contents/MacOS/BlitzKVM" $(if $(DEVICE),--device $(DEVICE))

clean:
	rm -rf build .build
