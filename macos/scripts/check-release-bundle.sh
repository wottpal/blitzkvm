#!/bin/bash
# make check-release-bundle passes the same file list as the remote target.
set -euo pipefail
app=$1
shift
resources="$app/Contents/Resources"
manifest=Support/Firmware.json
fail() { echo "release: $*" >&2; exit 2; }

cmp -s "$manifest" "$resources/Firmware/Firmware.json" || fail "missing or outdated Firmware.json"
count=$(plutil -extract builds raw "$manifest")
for ((i = 0; i < count; i++)); do
	tag=$(plutil -extract "builds.$i.tag" raw "$manifest")
	want=$(plutil -extract "builds.$i.sha256" raw "$manifest")
	file="$resources/Firmware/${tag//\//-}.xz"
	[[ -f $file ]] || fail "missing $file"
	hash=$(xz -dc "$file" | shasum -a 256) || fail "cannot unpack $file"
	[[ ${hash%% *} == "$want" ]] || fail "wrong SHA-256 for $tag"
done

for file in "$@"; do
	[[ -f $resources/Remote/$file ]] || fail "missing Remote/$file"
done
team=$(codesign -dv "$app" 2>&1 | sed -n 's/^TeamIdentifier=\([A-Z0-9]\{10\}\)$/\1/p')
[[ -n $team ]] || fail "the app has no signing team"
for file in blitzkvm-remote pam_blitzkvm.so; do
	codesign --verify --strict -R="anchor apple generic and certificate leaf[subject.OU] = \"$team\"" \
		"$resources/Remote/$file" || fail "Remote/$file is not signed by the app's team"
done
codesign --verify --strict "$app"
