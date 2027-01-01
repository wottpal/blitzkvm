#!/bin/sh
# Builds the Go engine (cmd/blitzkvm-mobile) as a static library for the
# platform Xcode builds for; the app target's first build phase. Go's own
# cache makes an unchanged engine cost under a second.
set -eu
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:/usr/local/go/bin:$HOME/go/bin"
command -v go >/dev/null || { echo "error: Go isn't installed (brew install go); the engine needs it" >&2; exit 1; }

case "$PLATFORM_NAME" in
iphoneos) target="arm64-apple-ios$IPHONEOS_DEPLOYMENT_TARGET" ;;
iphonesimulator) target="arm64-apple-ios$IPHONEOS_DEPLOYMENT_TARGET-simulator" ;;
*) echo "error: no engine for $PLATFORM_NAME" >&2; exit 1 ;;
esac

out="$BUILT_PRODUCTS_DIR/libblitzkvm-engine.a"
flags="-isysroot $SDKROOT -target $target"
cd "$SRCROOT/.."
mkdir -p "$BUILT_PRODUCTS_DIR"
# Xcode's variables for the app's own compiler must not reach cgo's.
cc="$(xcrun --sdk "$PLATFORM_NAME" -f clang) $flags"
for_ios() {
	env -i PATH="$PATH" HOME="$HOME" DEVELOPER_DIR="$DEVELOPER_DIR" \
		GOOS=ios GOARCH=arm64 CGO_ENABLED=1 CC="$cc" "$@"
}
for_ios go build -trimpath -ldflags "-s -w" -buildmode=c-archive -o "$out" ./cmd/blitzkvm-mobile
for_ios bash macos/scripts/licenses.sh --ios "$TARGET_BUILD_DIR/$UNLOCALIZED_RESOURCES_FOLDER_PATH/Licenses.txt"
