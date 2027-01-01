#!/bin/bash
# Run from macos/ after a complete Developer ID build. No key or network needed.
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
app="$tmp/BlitzKVM.app"
ditto build/BlitzKVM.app "$app"
resources="$app/Contents/Resources"
check() { make -s check-release-bundle APP="$app"; }
refuses() {
	local expected=$1 output
	shift
	if output=$("$@" 2>&1) || [[ $output != *"$expected"* ]]; then
		echo "expected refusal: $expected, got: $output" >&2
		exit 1
	fi
	echo "refused: $expected"
}

check
refuses 'no release notes' sh scripts/release.sh --check "$tmp/missing.md"
refuses 'absolute path' make -n release NOTES=relative.md
mv "$resources/Firmware" "$tmp/"
refuses 'missing or outdated Firmware.json' check
mv "$tmp/Firmware" "$resources/"
files=("$resources"/Firmware/*.xz)
mv "${files[0]}" "$tmp/original"
refuses "missing ${files[0]}" check
printf 'wrong build' | xz > "${files[0]}"
refuses 'wrong SHA-256' check
mv "$tmp/original" "${files[0]}"
mv "$resources/Remote" "$tmp/"
refuses 'missing Remote/' check
mv "$tmp/Remote" "$resources/"
mv "$resources/Remote/install.sh" "$tmp/"
refuses 'missing Remote/install.sh' check
mv "$tmp/install.sh" "$resources/Remote/"
codesign --force --sign - "$resources/Remote/pam_blitzkvm.so"
refuses "Remote/pam_blitzkvm.so is not signed by the app's team" check
