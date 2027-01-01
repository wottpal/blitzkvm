# Updating and releasing

How to update dependencies and release each part of BlitzKVM, in the order the parts depend on each other. Run commands from the repository root unless a step says otherwise.

[What ships from where](#what-ships-from-where) · [The release Mac](#the-release-mac) · [Dependencies](#update-dependencies) · [Firmware](#firmware) · [Mac app](#mac-app) · [Remote side](#remote-side-of-approvals) · [Relay](#relay) · [iPhone app](#iphone-app)

## Mandatory

- **Ask the owner first**, each time, before you push to `main`, push a firmware tag, notarize, publish a release, deploy the relay, upload the iPhone app or install anything on a real device.
- **Back up the update key.** Installed apps accept only updates signed with it. If it is lost, every user has to download the app again by hand. [How](#the-update-key).
- **Never commit the update key**, print it, or put it in CI. Nothing in CI holds a key: releases are built, notarized and signed on the release Mac.
- **Never rewrite `main`'s history.** The app's build number is the commit count, and an installed app only takes a higher one.
- **Never move or reuse a published tag** (`v…` here, `release/…-fork.…` in the firmware). The app's Licenses window links the firmware's source by its tag, as the GPL requires.

## What ships from where

| Part | How it reaches users | Source of its version |
|---|---|---|
| Mac app | GitHub release `v<version>` of this repository, with `appcast.xml`, which installed apps read (Sparkle) | `macos/Support/Info.plist.in` |
| BlitzKVM firmware | A tag in [wottpal/kvm](https://github.com/wottpal/kvm), and the binary inside the Mac app, which installs it from Device Settings. The fork has no GitHub releases and never updates itself | `macos/Support/Firmware.json` pins the build |
| JetKVM's own firmware | Also inside the Mac app, downloaded from JetKVM's release at build time | the same file |
| Remote side of approvals (`remote/`) | Inside the Mac app, which installs it on the remote Mac | the app's |
| Relay (`relay/`) | A Cloudflare Worker, deployed by the owner | none |
| iPhone app (`ios/`) | Not released; development builds only | `ios/Config/Base.xcconfig` |

When a change spans several parts, release them in this order. Devices update when their owners choose, so every part must keep working with older versions of the others:

1. **Relay**, if the change needs something new from it.
2. **`approval/`**: push it to this repository's `main`, then run `scripts/fork/sync_approval.sh ../blitzkvm` in `../kvm`. It copies the module and records the commit; the firmware's CI checks the copy against that pushed commit.
3. **App code that copes with the new firmware**, before the firmware is bundled. New abilities are used only where `getFirmwareFeatures` lists them.
4. **Firmware**: release it in `../kvm` and push its tag.
5. **Mac app**: pin the new firmware and raise the version in one commit (`macOS app: 0.7.0, with firmware 0.5.12-fork.5`), then release.
6. **Remote Macs**: reinstall the remote side from the released app.

## The release Mac

A fresh Mac needs these. None of the checks prints a secret.

| Needed | Set up | Check |
|---|---|---|
| Both repositories, side by side | [README › Setup](../README.md#setup) | `ls ../kvm/FORK.md` |
| Xcode in `/Applications/Xcode.app`, signed in with an Apple ID of the signing team | Xcode › Settings › Accounts | `xcodebuild -version`; the account shows only in Xcode |
| A "Developer ID Application" certificate with its private key | Import the `.p12` exported on another Mac, or create one in Xcode › Settings › Accounts › Manage Certificates | `security find-identity -v -p codesigning` |
| The current BlitzKVM release in `/Applications` | Download it | `codesign -dv /Applications/BlitzKVM.app 2>&1 \| grep TeamIdentifier` |
| The update key in the login keychain | [Restore it](#the-update-key) | [Compare the public halves](#the-update-key) |
| `gh`, signed in with write access to this repository | `gh auth login` | `gh auth status` |
| Go and `xz` | `brew install go xz`. Any recent Go downloads the pinned one; `xz` packs the firmware | `go version`, `xz --version` |
| Docker or OrbStack, and Node 22, for the firmware | `../kvm/README.md` › Playbook | `docker info`, `cat ../kvm/ui/.nvmrc` |
| Node 24 for the relay (as in CI), and a Cloudflare login to deploy it | `npx wrangler login` in `relay/` | `node --version`; `npx wrangler whoami` in `relay/` |

With several Developer ID certificates, the build picks the team that signed `/Applications/BlitzKVM.app`, and the first one if there is none. That is why the current release belongs there. A change of team resets Accessibility permission on users' Macs, and a remote Mac's approval daemon refuses updates from another team.

### The update key

Sparkle's tools arrive with the package: run `swift package --package-path macos resolve` once. They keep the key in the login keychain under the account `blitzkvm`.

```sh
bin=macos/.build/artifacts/sparkle/Sparkle/bin

# Check: both lines must be equal (public halves only).
"$bin/generate_keys" --account blitzkvm -p
plutil -extract SUPublicEDKey raw macos/Support/Info.plist.in

# Back up: put the file into the password manager, then delete it.
"$bin/generate_keys" --account blitzkvm -x <file>

# Restore from the backup, then delete the file.
"$bin/generate_keys" --account blitzkvm -f <file>
```

Don't run `generate_keys --account blitzkvm` without `-p`, `-x` or `-f` on a Mac that lacks the key: it makes a new one that no installed app trusts. Keep the exported file out of synced folders and out of the repository.

## Update dependencies

Leave releases younger than about two weeks for the next round, except security fixes. Make one commit per group below.

**Go modules.** The repository has three:

- Root: `go list -m -u all`, `go get <module>@<version>`, `go mod tidy`.
- `approval/`: the firmware builds it too. Keep its `go` line at 1.26 and its only requirement (`golang.org/x/crypto`) as low as it can be. If `go get` raises the `go` line, take an older version. Run `go mod tidy` in the root afterwards.
- `third_party/openh264-go`: vendored with static libraries, without dependencies. Only the emulator and tests use it. Leave it alone unless they need a fix, and then keep this repository's change to its Windows linker settings (`git log -- third_party/openh264-go`).

After changing a module that the helper links, run `make -C macos licenses`. It fails on a module without a license file.

**Go itself.** `git grep -nE 'go?1\.2[67]\.'` finds every mention.

| Version | Where |
|---|---|
| This repository's Go | `toolchain` in `go.mod`. CI, the app and the iPhone engine follow it |
| The firmware's Go | `GOTOOLCHAIN` in `.github/workflows/ci.yml` must match `../kvm/Dockerfile.build`. In `../kvm` it is also in two workflows, README.md and FORK.md (D15) |
| `govulncheck` | Twice in the `Makefile`'s `vulncheck`, and in `../kvm/README.md` |

**Swift packages.** Sparkle is the only one. Change `exact:` in `macos/Package.swift`, run `swift package --package-path macos resolve`, commit `Package.resolved` with it, and run `make -C macos selftest-update`.

**Relay.** [relay/README.md › Development](../relay/README.md#development) has the npm steps and when to touch `compatibility_date`.

**GitHub Actions** are pinned to a commit with the version as a comment, in `ci.yml` and `webui-smoke.yml`. Get a version's commit with:

```sh
gh api repos/actions/checkout/commits/v7.0.1 --jq .sha
```

`ci.yml` also names the runner images and the iPhone simulator. Run `actionlint` after editing a workflow.

**Check afterwards:**

```sh
make check                                                       # needs a clean tree: commit first
GOTOOLCHAIN=go1.26.12 go -C approval test -race -count=1 ./...   # the firmware's Go, as in ci.yml
npm --prefix relay ci && npm --prefix relay run typecheck && npm --prefix relay test
make -C macos selftest && make -C macos selftest-extras          # the app end to end
```

After a WebRTC (pion) update, also run the [self-tests for video, audio and roaming](../macos/README.md#checks-by-what-you-changed) and the [iPhone app's tests](../ios/README.md).

## Firmware

The firmware is built and tagged in `../kvm`. Its [README.md › Playbook](https://github.com/wottpal/kvm/blob/dev/README.md#playbook) has the commands and the release steps, its [FORK.md › Releases](https://github.com/wottpal/kvm/blob/dev/FORK.md#releases) every release. In short:

1. Push the change to `dev` and wait for CI.
2. Build `bin/jetkvm_app` from that clean commit, and keep a copy outside `bin/`. This very file has to ship: the binary embeds the commit and the build time, so a rebuild never has the same SHA-256.
3. Tag the commit `release/<JetKVM version>-fork.<n>` and push only that tag.
4. Record SHA-256, size and changes in FORK.md, in a commit of its own.

Testing on a device needs the owner's go-ahead. [`firmware/DEPLOY.md`](../firmware/DEPLOY.md#test-run-without-installing) says how to try a build without installing it.

### Recommended setup: two checkouts side by side

```
<folder>/blitzkvm    this repository, on main
<folder>/kvm         the firmware, on dev; its build is bin/jetkvm_app
```

With this layout nothing needs a path. `make -C macos firmware` (and so `make -C macos app`) takes the binary from `../kvm`, a unit test compares `macos/Support/InstallGuard.sh` with the fork's `scripts/fork/install_guard.sh`, and `sync_approval.sh` finds `approval/`. For a binary elsewhere, set `FORK_BINARY=/path/to/jetkvm_app` (an absolute path).

**Every build in `../kvm` overwrites `bin/jetkvm_app`**, test builds too. Copy the released binary aside before you build something else, or [take it back out of an app](#restore-the-pinned-binary).

### Bundle a new BlitzKVM build

Edit the `blitzkvm` entry in `macos/Support/Firmware.json`:

| Field | Value |
|---|---|
| `kind`, `models` | Unchanged for the JetKVM. Another model: [DEVICES.md](DEVICES.md) |
| `tag` | The pushed tag. It names the file in the app and the source link in Licenses |
| `sha256` | `shasum -a 256 ../kvm/bin/jetkvm_app`, the same as in FORK.md |
| `size` | `stat -f %z ../kvm/bin/jetkvm_app` |
| `features` | All names in `firmwareFeatures` in `../kvm/fork_features.go`. A device that lists a feature missing here shows as "A newer BlitzKVM build" and is offered no update |

Then run `make -C macos firmware`:

- **`bundled …`:** done. A build that was bundled before is kept in `macos/build/firmware`. The command then prints nothing and doesn't look at the binary again, so a wrong one shows up only after `make -C macos clean` or a new pin.
- **`error: … is …, Support/Firmware.json pins …`:** the binary isn't the released one, and the build stops. Rebuilding the tag can't help. [Restore the pinned binary](#restore-the-pinned-binary), or make a new firmware release. Don't pin whatever happens to be in `bin/`.
- **`warning: … not found: … left out`:** the command still succeeds and the app is built **without** that firmware. This is meant for contributors and CI. Never release such an app ([step 3](#release-a-version)).

Also update, when they changed in the firmware:

- `macos/Support/InstallGuard.sh`: a copy of the fork's guard; `make -C macos test` compares them.
- The MCP tools agents get: `pkg/emulator/mcp_tools.json` and `AgentToolCatalog.swift` hold the same list.
- A new feature's users: `pkg/client/client.go` (`Feature…`) for the session, `macos/Sources/BlitzKVM/JetKVMSetup.swift` for Device Settings, and the emulator.

### Restore the pinned binary

Any `BlitzKVM.app` that ships the pinned release contains the binary: the installed one, or `BlitzKVM.zip` of a GitHub release (FORK.md › Releases names the app version). For `release/0.5.12-fork.5`:

```sh
xz -dc /Applications/BlitzKVM.app/Contents/Resources/Firmware/release-0.5.12-fork.5.xz > /tmp/jetkvm_app
shasum -a 256 /tmp/jetkvm_app; plutil -extract builds.0.sha256 raw macos/Support/Firmware.json   # must be equal
make -C macos firmware FORK_BINARY=/tmp/jetkvm_app
```

This leaves your own build in `../kvm/bin` alone. Copy the file there if the released one should be back in its place.

### Bump JetKVM's own build

In the `stock` entry, change `tag`, `url`, `sha256` and `size`. Take the hash from the release's own `.sha256` file and check it against the binary:

```sh
dir=$(mktemp -d)
gh release download release/0.5.12 -R jetkvm/kvm -p 'jetkvm_app*' -D "$dir"
cat "$dir/jetkvm_app.sha256"; shasum -a 256 "$dir/jetkvm_app"; stat -f %z "$dir/jetkvm_app"
```

For a new JetKVM version, test the app with it first, then update the supported range in [README › Requirements](../README.md#requirements) and the [guide](GUIDE.md#blitzkvm-firmware).

### Licenses

`make -C macos licenses` writes the firmware's source links from the tags in `Firmware.json`. When a firmware contains a new third-party library, add its license to `macos/Support/Licenses/` and to `macos/scripts/licenses.sh`.

## Mac app

### Release a version

1. **Prepare.** Raise `CFBundleShortVersionString` in `macos/Support/Info.plist.in`, with the firmware pin if it changes. The build number follows from the commit count. Update the docs that describe the change.
2. **Test.** Run `make check` and the [self-tests for what changed](../macos/README.md#checks-by-what-you-changed). If you touched updates, signing or Sparkle, run `make -C macos selftest-update`.
3. **Check what the app contains.** A missing firmware or remote side is only a warning in the build, and nothing later stops the release:

   ```sh
   make -C macos app
   ls macos/build/BlitzKVM.app/Contents/Resources/Firmware   # Firmware.json and one .xz per build in it
   ls macos/build/BlitzKVM.app/Contents/Resources/Remote     # blitzkvm-remote, pam_blitzkvm.so, 2 plists, 2 scripts
   ```

4. **Push** the commit to `main` and wait for CI.
5. **Write the release notes** in Markdown, outside the repository. The update window and the GitHub release show them.
6. **Check what the script checks**, because it does so only after the upload to Apple: the tree is clean, `HEAD` is `origin/main`, and the tag is new.

   ```sh
   git fetch origin main && git status -sb && git rev-parse HEAD origin/main
   gh release view v<version> -R wottpal/blitzkvm     # must say: release not found
   ```

7. **Release.** Give the notes as an absolute path; a relative one is looked up in `macos/`.

   ```sh
   make -C macos release NOTES=/tmp/notes.md
   ```

This builds and signs the app, has Apple notarize it (usually a few minutes) and runs `macos/scripts/release.sh`. The script refuses uncommitted changes, a `HEAD` that isn't `origin/main`, an app that isn't notarized or isn't of `HEAD`, a keychain key that doesn't match `SUPublicEDKey`, and an existing release. Then it signs the appcast, makes delta updates from the last five releases and publishes `v<version>` as the latest release. macOS may ask to let `generate_keys` and `generate_appcast` use the key: allow it.

### Verify after publishing

```sh
gh release view v<version> -R wottpal/blitzkvm   # not a draft; BlitzKVM.zip, appcast.xml, SHA256SUMS.txt, *.delta
curl -fsSL https://github.com/wottpal/blitzkvm/releases/latest/download/appcast.xml | grep -E '<sparkle:(version|shortVersionString)>'

dir=$(mktemp -d)
gh release download v<version> -R wottpal/blitzkvm -p BlitzKVM.zip -p SHA256SUMS.txt -D "$dir"
(cd "$dir" && shasum -a 256 -c SHA256SUMS.txt && ditto -x -k BlitzKVM.zip app)
xcrun stapler validate "$dir/app/BlitzKVM.app"
spctl --assess --type execute -vv "$dir/app/BlitzKVM.app"   # accepted, Notarized Developer ID
git fetch --tags origin
```

The appcast must name the new version. Then choose BlitzKVM › Check for Updates… in an installed older version, and check that it updates, starts and connects.

### When it fails halfway

Nothing reaches users before the last step: `gh` uploads into a draft and publishes it at the end.

| What happened | What to do |
|---|---|
| `notarize needs a Developer ID Application identity` | The certificate is missing ([release Mac](#the-release-mac)) |
| The upload to Apple fails | Read the last lines. Check that Xcode is still signed in and that the team has no agreement to accept, then run the command again |
| `not notarized after 30 minutes` | The last output from Apple is printed below it. Run the command again; it uploads a new build |
| `release: …` refuses, and the fix needs no commit (wrong notes path, missing key, no network) | Fix it, then run only the last step: `sh macos/scripts/release.sh /tmp/notes.md`. Don't run `make -C macos app` in between, it replaces the notarized app |
| `release: …` refuses, and the fix needs a commit | Push it and start again with `make -C macos release` |
| `gh` fails during the upload | It tries to remove its draft. Look at `gh release list -R wottpal/blitzkvm`. If `v<version>` is still there **as a draft**, delete it with `gh release delete v<version> -R wottpal/blitzkvm`, then run the last step as above |

### A bad release

Sparkle never installs a lower build number, so there is no way to send installed apps back. Stop the spread, then fix forward:

1. **Make the previous release the latest again** (ask the owner). Its own signed appcast is then the feed:

   ```sh
   gh release edit v<previous> -R wottpal/blitzkvm --latest
   ```

   Macs that haven't updated stop being offered the bad version. Macs that have it see no update, and one that has already downloaded it may still install it.
2. **Release a fix under a new version**, if need be a `git revert` of the bad commits. Its commit count is higher, so every Mac takes it, also those with the bad version.
3. **Don't delete the bad release** or reuse its version. The next release makes a delta from its archive. Add a warning to its notes on GitHub; the notes inside the appcast are signed and stay as they are.

If the bad version doesn't start or can't update itself, its users have to download the fix by hand. Say so at the top of the fix's notes.

For bad **firmware**, release a new fork build and a new app that pins it. Don't pin an older build again: devices that list more features than it has are offered no update. Until then, users can go back with Device Settings › JetKVM › Firmware › Switch to JetKVM….

### Test the updater

`make -C macos selftest-update` runs the whole path without publishing, on the release Mac only, because it signs with the real update key. An older copy of the app finds a newer one in a local appcast and installs it when it quits, once from the archive and once from a delta. An archive changed after signing must be refused. The copies have a bundle identifier of their own, so your app's update settings stay as they are.

To try a feed by hand, start the app with `BLITZKVM_UPDATE_FEED=<appcast URL>`. The feed must be signed too (`SURequireSignedFeed`).

## Remote side of approvals

`make -C macos app` builds `remote/` and signs it with the app's identity. If that build fails, the app is built without it, with a warning.

Updating the app doesn't update remote Macs, and nothing in the app shows that one is behind. The owner of each picks Device Settings › Remote Computer › Approvals › Reinstall on …, so say in the release notes when that is needed. What Reinstall does, and when it asks for the Mac's password: [remote/README.md](../remote/README.md#how-a-build-reaches-a-remote-mac).

## Relay

The owner deploys it, from a clean, pushed `main` after the relay's tests pass. A deploy takes effect at once for every JetKVM that uses the relay, so it must keep serving released apps and firmware. Follow relay/README.md: [update a deployed relay](../relay/README.md#update-a-deployed-relay), [check it](../relay/README.md#check-it), [roll back](../relay/README.md#roll-back).

## iPhone app

The iPhone app isn't released. To put a development build on an iPhone, see [Install a development build](../ios/README.md#install-a-development-build-on-an-iphone); what a TestFlight or App Store release takes is in [TestFlight and App Store](../ios/README.md#testflight-and-app-store). It contains the engine, renderer and decoder of the commit it was built from, so changes to them reach an iPhone only with a new build.
