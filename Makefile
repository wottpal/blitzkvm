.PHONY: typing build engine emulator test test-race test-timing approvals-rig-test vet vulncheck generate generate-check layouts maclayouts check app

GO ?= go

build:
	$(GO) build ./...

# Helper process used by the native macOS app (one process per device session).
engine:
	$(GO) build -trimpath -o bin/blitzkvm-engine ./cmd/blitzkvm-engine

# Local fake JetKVM for manual testing: `make emulator` then connect to http://127.0.0.1:8080
emulator:
	$(GO) run ./test/emulator-serve

test:
	$(GO) test -count=1 -p 1 ./...
	$(GO) -C approval test -count=1 ./...
	cd third_party/openh264-go && $(GO) test -count=1 ./...

test-race:
	$(GO) test -race -count=1 -p 1 ./...
	$(GO) -C approval test -race -count=1 ./...

# Timing-sensitive tests skip themselves under the race detector.
test-timing:
	$(GO) test -count=1 -run 'TestPacketLossIsRepairedByNACK|TestNACKRepairAtLongRoundTrips' ./pkg/emulator

# The approvals test rig's end-to-end tests (tools/approvals-rig), against
# the emulator's broker and, where it is built (make -C remote), the remote
# daemon in user mode. Opt-in: not part of test or check, which skip them.
approvals-rig-test:
	BLITZKVM_APPROVALS_RIG=1 $(GO) test -race -count=1 ./tools/approvals-rig/...

vet:
	$(GO) vet ./...
	$(GO) -C approval vet ./...

vulncheck:
	$(GO) run golang.org/x/vuln/cmd/govulncheck@v1.11.0 ./...
	$(GO) run -C approval golang.org/x/vuln/cmd/govulncheck@v1.11.0 ./...

generate:
	$(GO) generate ./...

# Fails if generated code is out of date (or the tree has other changes).
generate-check: generate
	git diff --exit-code

# Regenerate keyboard layout tables from a jetkvm/kvm checkout:
#   make layouts UPSTREAM=../kvm
layouts:
	@test -n "$(UPSTREAM)" || { echo "usage: make layouts UPSTREAM=../kvm" >&2; exit 2; }
	$(GO) run ./scripts/genlayouts -upstream $(UPSTREAM) -ref "$$(git -C $(UPSTREAM) describe --always --tags)" > pkg/input/layouts_gen.go.tmp || { rm -f pkg/input/layouts_gen.go.tmp; exit 1; }
	mv pkg/input/layouts_gen.go.tmp pkg/input/layouts_gen.go

# Regenerate how a Mac types clipboard sync's installer on each layout, from
# the keyboard layouts of the macOS this runs on:
#   make maclayouts
maclayouts:
	swift scripts/genmaclayouts.swift | gofmt > pkg/input/maclayouts_gen.go.tmp
	mv pkg/input/maclayouts_gen.go.tmp pkg/input/maclayouts_gen.go

# The same steps as .github/workflows/ci.yml.
check: vet generate-check test-race test-timing vulncheck
	cd third_party/openh264-go && $(GO) test -count=1 ./...
	sh firmware/test-fw.sh
	swift test --package-path apple/RemoteControlKit
	$(MAKE) -C macos test

# Native macOS app (builds the Go engine helper and bundles it).
app:
	$(MAKE) -C macos app

# The iPhone app's typing tables: which key presses type each character on a
# PC (pkg/input's layouts) and on a Mac (the layouts macOS ships).
TYPING := apple/RemoteControlKit/Sources/RemoteControlKit/Resources
typing:
	go run ./scripts/gentyping > $(TYPING)/typing-pc.json
	swift scripts/gentyping.swift > $(TYPING)/typing-mac.json
