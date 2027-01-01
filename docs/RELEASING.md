# Updating and releasing

## Releases and updates

The app updates itself with [Sparkle](https://sparkle-project.org) (`Updater.swift`) from `SUFeedURL`, the appcast of the latest GitHub release. Info.plist requires a signed feed and archive verification before extraction (`SURequireSignedFeed`, `SUVerifyUpdateBeforeExtraction`), and its `SUPublicEDKey` is the public half of the update key, whose private half is in the maintainer's login keychain (Sparkle's `generate_keys`, account `blitzkvm`). Releases are built, notarized and signed on that Mac; nothing in CI holds a key.

To release: set `CFBundleShortVersionString` in `macos/Support/Info.plist.in`, commit and push to `main`, write the release notes (Markdown, they appear in the update window), then run `make -C macos release NOTES=notes.md` from the repository root. `macos/scripts/release.sh` refuses a dirty tree, a HEAD that isn't `origin/main`, an app that isn't notarized or isn't of HEAD, an existing tag, and a keychain key that doesn't match `SUPublicEDKey`. It then signs the appcast (`generate_appcast`, release notes embedded) and creates release `v<version>` with `BlitzKVM.zip`, `appcast.xml` and `SHA256SUMS.txt`, marked latest. The build number is the commit count, so every release outranks the last.

Mandatory:
- **Back up the update key** (`macos/.build/artifacts/sparkle/Sparkle/bin/generate_keys --account blitzkvm -x <file>`, into a password manager, then delete the file). Without it, installed apps can't verify any later update and every user has to download the app again by hand.
- **Never commit the key** or put it in CI.

`make -C macos selftest-update` tests the whole path before a release: an older copy (another bundle identifier, so your own app's update settings stay untouched) runs a self-test with `BLITZKVM_UPDATE_FEED` pointing at a local appcast signed with the real key, and must have installed the newer copy once it quits; an archive changed after signing must not be installed. Self-tests check for updates only when `BLITZKVM_UPDATE_FEED` is set.

