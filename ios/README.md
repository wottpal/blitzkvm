# BlitzKVM for iPhone

Shows and controls the computers behind your JetKVMs, and approves what they ask for. How to use it is in the [guide](../docs/GUIDE.md#on-the-iphone); this is for those who build it.

- **Remote control** connects straight to the JetKVM, in the local network or over a VPN, with the same Go engine as the Mac app. The engine runs inside the app (`cmd/blitzkvm-mobile`, a C library) and speaks the same frames, over a socket pair.
- **Approvals** ([`approval/PROTOCOL.md`](../approval/PROTOCOL.md)) go only through the relay ([`relay/`](../relay/README.md)). Everything the iPhone sends and receives there is a sealed box in a request signed with its own keys: the relay sees neither the request nor a password.

## Rules

The [repository's rules](../README.md#rules-for-contributors-and-agents) apply. On top of them, for this app:

1. **`project.yml` is the source of the Xcode project.** To change targets, files, settings, entitlements or Info.plist keys, edit `project.yml`, run `xcodegen` in `ios/` and commit both. Don't edit `BlitzKVM.xcodeproj`, the `Info.plist` files or the `.entitlements` files by hand or in Xcode's editors: the next `xcodegen` overwrites them. (Each run also changes a random ID on two `ApprovalKit` lines of `project.pbxproj`; that alone is nothing to commit.)
2. **Some files are the Mac app's.** The decoder, renderer, audio player, engine client and all of `JetKVMCore` are compiled from `macos/Sources` (`project.yml` lists them). Change them for both apps and run both apps' tests.
3. **`SessionLayout` decides from the space there is,** the fold (`reservedRegions(kind: .division)`) and the keyboard, never from the device's model. Add a pose there, with a test.
4. **Nothing goes to TestFlight or the App Store without the owner.** That includes any upload to Apple.
5. **The signing team stays in `Config/Local.xcconfig`,** which is gitignored. Xcode's Signing & Capabilities editor writes it into the project instead: don't use it.

## Requirements

- Xcode 27.1 or later: the iOS 27.1 SDK knows the iPhone Duo's fold. The code builds in the Swift 5 language mode.
- Xcode's watchOS platform (Settings › Components), for the Apple Watch app inside the iPhone app.
- Go: a build phase (`scripts/build-engine.sh`) builds the engine. Any recent `go` downloads the version `go.mod` pins.
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`), only to change the project.
- An iPhone with iOS 18 or later, with Face ID or Touch ID and a passcode for approvals. The [simulator](#simulator) does for most work.
- To control a computer: a JetKVM or the emulator. For approvals: a JetKVM with the BlitzKVM firmware, a relay, and a Mac with BlitzKVM that owns the JetKVM's approvals.

## Build and sign

Run all commands from the repository root. The simulator, the tests and an unsigned build need no team:

```sh
# what CI builds: the app and the notification extension for iPhone, unsigned
xcodebuild build -project ios/BlitzKVM.xcodeproj -scheme BlitzKVM -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO
```

To sign, name your team once:

```sh
cp ios/Config/Local.xcconfig.example ios/Config/Local.xcconfig
# then set DEVELOPMENT_TEAM in it (Xcode › Settings › Accounts, or developer.apple.com › Membership)
```

Signing is automatic. The first signed build registers these with the team:

- the App IDs `com.fmdlabs.blitzkvm`, `com.fmdlabs.blitzkvm.notifications` and `com.fmdlabs.blitzkvm.watchkitapp`;
- Push Notifications and Time Sensitive Notifications;
- the App Group `group.com.fmdlabs.blitzkvm`, which holds the paired JetKVMs and their rosters;
- the keychain group `<team>.com.fmdlabs.blitzkvm.shared`, which holds the approver's keys. The extension reads the seal key from it. Info.plist repeats the group as `BKKeychainAccessGroup`; a build without a team uses the default group.

### Unit tests

```sh
xcodebuild test -project ios/BlitzKVM.xcodeproj -scheme BlitzKVM -destination 'platform=iOS Simulator,name=iPhone Duo'
swift test --package-path apple/RemoteControlKit   # gestures, zoom, layout, typing: seconds, no simulator
swift test --package-path apple/ApprovalKit        # the protocol, and how requests read
```

CI uses `name=iPhone Duo,OS=27.1` ([`ci.yml`](../.github/workflows/ci.yml)). Without `OS=`, Xcode takes the newest runtime, and the named simulator has to exist there. `xcodebuild -showdestinations -project ios/BlitzKVM.xcodeproj -scheme BlitzKVM` lists yours; any iPhone will do.

## Simulator

**Remote control.** Start the emulator, then build, install and launch the app:

```sh
go run ./test/emulator-serve serve --log-inputs     # its own terminal; http://127.0.0.1:8080, no password

xcodebuild build -project ios/BlitzKVM.xcodeproj -scheme BlitzKVM -destination 'generic/platform=iOS Simulator' -derivedDataPath ios/build/sim
xcrun simctl boot 'iPhone Duo'                      # fails if it already runs; `open -a DeviceHub` shows it
xcrun simctl install booted ios/build/sim/Build/Products/Debug-iphonesimulator/BlitzKVM.app
xcrun simctl launch booted com.fmdlabs.blitzkvm -h264 YES
```

`booted` picks any running simulator: with more than one, name it or use its ID. In the app, choose Add Computer › Enter Address and enter `127.0.0.1:8080`. Clicks and keys then show up in the emulator's terminal.

- `-h264 YES` (Debug builds only) is needed because the emulator's live picture is H.264. With an H.265 clip (`--replay-h265`) leave it out.
- In Xcode, such arguments go to Product › Scheme › Edit Scheme › Run › Arguments. The scheme is shared and generated, so don't commit them.
- A Debug build compares pictures slowly and falls behind at high resolutions. Judge speed with a Release build.

**Approvals.** The simulator can't create Secure Enclave keys, so the app uses software keys there (Settings shows "Development Keys") and asks for Face ID only if it is enrolled. `-demo` (Debug builds only) shows a paired JetKVM with five open requests and an answered one, in memory and without a network:

| Argument | Shows |
|---|---|
| `-demo-screen requests` or `settings` | that tab first |
| `-demo-open 0` to `5` | a request: sudo, password dialog, 1Password, confirm, unlock, answered |

## Install a development build on an iPhone

What has been tried: the build commands without signing, and the syntax of every `devicectl` command (Xcode 27.3). The signed build, the installation and what follows it weren't run for this runbook. Correct it where your iPhone behaves differently.

### 1. Prepare once

1. Set the team in `ios/Config/Local.xcconfig` ([Build and sign](#build-and-sign)).
2. Sign in to Xcode with an Apple Account of that team (Xcode › Settings › Accounts). The command line uses this account too.
3. Connect the iPhone by cable, unlock it, tap **Trust** and enter its passcode.
4. Turn on Developer Mode: Settings › Privacy & Security › Developer Mode, restart, then confirm after the restart. The switch appears only once the iPhone has started pairing with a Mac.

### 2a. In Xcode

Open `ios/BlitzKVM.xcodeproj`, choose the scheme BlitzKVM and your iPhone as the destination, and press Run (⌘R). Xcode registers the iPhone with the team, builds Debug, installs and launches.

### 2b. On the command line

Agents: ask the owner before you install on their iPhone.

```sh
# real iPhones only: the plain list has simulators too, often with the same model names
xcrun devicectl list devices --filter "Fidelity = 'physical'"
IPHONE='<Identifier from that list>'

xcodebuild build -project ios/BlitzKVM.xcodeproj -scheme BlitzKVM -configuration Debug \
  -destination "platform=iOS,id=$IPHONE" -derivedDataPath ios/build/device \
  -allowProvisioningUpdates -allowProvisioningDeviceRegistration

xcrun devicectl device install app --device "$IPHONE" ios/build/device/Build/Products/Debug-iphoneos/BlitzKVM.app
xcrun devicectl device process launch --device "$IPHONE" --terminate-existing com.fmdlabs.blitzkvm
```

- `-allowProvisioningUpdates` lets `xcodebuild` create App IDs, certificates and profiles in the team's account. `-allowProvisioningDeviceRegistration` adds the iPhone to it, which uses one of the team's yearly device slots. Once the iPhone is registered, leave that one out.
- Keep the iPhone unlocked for installing and launching.
- App arguments go after `--`: `… launch --device "$IPHONE" --terminate-existing com.fmdlabs.blitzkvm -- -demo`.

On the first launch, allow Local Network when the app asks: without it the app reaches no JetKVM in the local network.

**Over Wi-Fi:** once paired by cable, the iPhone should take the same commands without it, with both on the same network and the iPhone unlocked. If the list says `unavailable`, connect the cable.

### Debug or Release

Use **Debug**, unless you want to judge speed. For Release, build with `-configuration Release` and install from `Release-iphoneos`.

Push notifications don't work in a Release build installed this way. An iPhone's push token belongs to one of Apple's two push services, and the signature decides which. The app tells the relay which one to use, but goes by the build configuration (`ApproverSession.apnsEnvironment`):

| Build | Signature | Token is for | App tells the relay | Push |
|---|---|---|---|---|
| Debug | development | sandbox | `sandbox` | works |
| Release | development | sandbox | `production` | fails: Apple answers `BadDeviceToken`, the relay drops the token |
| Release | TestFlight or App Store | production | `production` | should work, never tried |

Settings › Push still says "Registered" in the failing case. Requests then show only while the app is open. Launching a Debug build registers the token correctly again.

### Update, expiry, removal

- **Update:** install over the old build. The same team and bundle ID keep the saved computers, their passwords, the approval keys and the pairings. Debug and Release builds replace each other.
- **Expiry:** a development profile lasts a year with a paid team and 7 days with a free one. After that the app no longer opens; build and install again, and the data is still there.
- **Removal:** deleting the app removes the saved computers and the pairings, so you add and pair again. iOS may keep its keychain items, passwords and keys included. To leave nothing behind, first remove the computers and use Settings › Reset Keys… in the app, which also takes this iPhone's push token off the relay, and have an owner remove the iPhone from the approvers on their Mac.

### Logs

```sh
xcrun devicectl device copy from --device "$IPHONE" --domain-type appDataContainer --domain-identifier com.fmdlabs.blitzkvm \
  --source Library/Logs/BlitzKVM/app.log --destination /tmp/blitzkvm-iphone.log
```

`app.log` has the app's own lines: connections and failed saves. The engine's errors aren't in it. They go to stderr, which you see in Xcode's console, or by launching with `--console` (it stays attached until the app ends). Logs contain your devices' addresses: don't paste them into an issue as they are.

### Without the FMD Labs team

Bundle IDs and App Groups belong to one team, so another team needs its own. Change these, run `xcodegen`, and keep the changes out of your commits:

- in `project.yml`: `PRODUCT_BUNDLE_IDENTIFIER` of the app and the extension (the extension's must start with the app's), the App Group in both targets, and the keychain group in both targets' entitlements and `BKKeychainAccessGroup`;
- in `Shared/AppConfig.swift`: `appGroup`, the same as in `project.yml`;
- in `Config/Local.xcconfig`: your team.

Use your bundle ID in the commands above. Remote control works as before. Approvals work while the app is open, but pushes from FMD Labs' relay can't reach your app: that takes [your own relay](../relay/README.md#deploy) with your team's push key and your bundle ID as `APNS_TOPIC`.

A free Apple Account can't sign Push Notifications or Time Sensitive Notifications ([Apple's table](https://developer.apple.com/help/account/reference/supported-capabilities-ios/)): also remove `aps-environment` and `com.apple.developer.usernotifications.time-sensitive` from `project.yml`.

### When it fails

| Message | Do |
|---|---|
| `Signing for "BlitzKVM" requires a development team` | Create `Local.xcconfig` with the team |
| `error: Go isn't installed` | `brew install go` |
| `No profiles for 'com.fmdlabs.blitzkvm' were found`, `No Accounts` | Sign in to Xcode, and build with `-allowProvisioningUpdates` |
| The bundle ID isn't available or can't be registered | Your team isn't the one that owns it: see [above](#without-the-fmd-labs-team) |
| `errSecInternalComponent` from `codesign` | The login keychain is locked, usual over SSH: build in a session on the Mac itself, and allow `codesign` to use the key |
| `The specified device was not found` | Use the Identifier from the filtered list |
| Device `unavailable`, or Developer Mode is off | Cable, unlock, Developer Mode |
| The app can't be installed or verified | The profile lacks this iPhone: build again with both `-allowProvisioning…` options |
| The app can't be launched, the device is locked | Unlock the iPhone and launch again |
| "Untrusted Developer" on the iPhone | Settings › General › VPN & Device Management, trust the account |

## TestFlight and App Store

The app isn't released, and releasing it needs the owner. This is what the project has today and what a first TestFlight build still takes.

**In place**

- Version 0.1.0, build 1 (`MARKETING_VERSION`, `CURRENT_PROJECT_VERSION` in `Config/Base.xcconfig`; the extension takes the same).
- The scheme archives Release, with symbols. An unsigned archive builds.
- `aps-environment` is `development` in `project.yml`. That is right: automatic signing for the App Store uses `production`.
- Release builds register with the relay as `production`, and the relay then uses Apple's production push service ([`relay/src/apns.ts`](../relay/src/apns.ts)).
- App icon and usage texts for the camera, Face ID and the local network.
- [Privacy manifests](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitype) for each target. Both read App Group defaults (`1C8F.1`) and private defaults (`CA92.1`, the extension's fallback). Only the app measures intervals and runs timers (`35F9.1`) and reads file metadata in its container (`C617.1`, including log size). Check both Release executables with `nm -u` and check the sources again when dependencies change. The app links the Go engine.
- Settings › About › Licenses shows BlitzKVM, AMD FSR 1, Go and the modules that `cmd/blitzkvm-mobile` uses on iOS. The engine build runs `macos/scripts/licenses.sh --ios` with the same Go settings. A missing license stops the build.

**To do before the first upload**

- [ ] **App Store Connect:** a record for `com.fmdlabs.blitzkvm`, and a distribution certificate the team can use.
- [ ] **Export compliance:** the app encrypts with more than iOS's own code (the engine's TLS and DTLS-SRTP come from Go modules), and `ITSAppUsesNonExemptEncryption` isn't set, so App Store Connect asks with every upload. The owner decides the answer. Apple [asks for a French declaration](https://developer.apple.com/help/app-store-connect/reference/app-information/export-compliance-documentation-for-encryption/) if an app with such encryption is sold in France.
- [ ] **Push key:** check that the relay's APNs key covers production. Apple lets a key be limited to one environment.
- [ ] **Build number:** raise `CURRENT_PROJECT_VERSION` for every further upload.

**To do before external testers or the App Store**

- [ ] **`NSAllowsArbitraryLoads`** is on, because JetKVMs answer over plain http at any address. App Review asks for a justification.
- [ ] **A way to review it:** reviewers have no JetKVM, and `-demo` isn't in Release builds.
- [ ] Privacy policy, App Privacy answers, screenshots and description.

**Optional:** the [notification filtering entitlement](#withdrawn-requests). Without it the app works, with one more quiet note.

**Archive and export.** Only the archive was tried, and only unsigned. Save this as `ios/build/ExportOptions.plist`:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key><string>app-store-connect</string>
	<key>destination</key><string>export</string>
	<key>signingStyle</key><string>automatic</string>
	<key>manageAppVersionAndBuildNumber</key><false/>
</dict>
</plist>
```

```sh
xcodebuild archive -project ios/BlitzKVM.xcodeproj -scheme BlitzKVM -destination 'generic/platform=iOS' \
  -archivePath ios/build/BlitzKVM.xcarchive -allowProvisioningUpdates
xcodebuild -exportArchive -archivePath ios/build/BlitzKVM.xcarchive -exportPath ios/build/export \
  -exportOptionsPlist ios/build/ExportOptions.plist -allowProvisioningUpdates

# the exported app should say production
unzip -q -o ios/build/export/BlitzKVM.ipa -d ios/build/export/ipa
codesign -d --entitlements - ios/build/export/ipa/Payload/BlitzKVM.app
```

`export` leaves the `.ipa` on this Mac. **`upload` instead sends the build to Apple: only the owner does that,** here or with Distribute App in Xcode's Organizer. Then test a push on a TestFlight build: it is the first one to use the production service.

## Push notifications

The relay sends them; the app holds no secret. The relay needs the APNs key of the team that signs the app ([relay › Deploy](../relay/README.md#deploy)). Without it the relay queues boxes but pushes nothing, and the app sees requests only while it is open.

The app registers its token with a JetKVM's relay once that JetKVM has admitted it, and again at each launch. Which push service it names is explained under [Debug or Release](#debug-or-release).

A push is a Time Sensitive alert (category `APPROVAL`) with `{"bka":{"b":<broker>,"x":<box>}}`. The extension opens the box with the seal key, checks the request against the roster the app saved in the App Group, and shows "<computer>: <title>" and "Code <code> · <kind>". If anything doesn't check out, the relay's generic text stays. **Deny** works from the notification, after unlocking: the transport key signs it. Approving always happens in the app, because Face ID can't run in an extension.

A request that checked out and needs no password gets the category `APPROVAL_CHECKED`, and its detail, processes and unsigned code in `userInfo`. The iPhone treats it like the others. The Watch, to which iOS forwards notifications while the iPhone is locked, offers **Approve** on it. The relay writes the push and could send one the extension never sees, so before it approves, the Watch compares what the notification showed with the request it checked itself (`NotificationText.isShown`); if they differ, it approves nothing and says so.

When a request ends, the broker sends a quiet push. The extension removes the request's earlier notifications and shows how it ended ("Approved on …", "Expired"). If the action fails later or the computer disconnects, another quiet push corrects that (firmware 0.5.11-fork.2 or later).

### Withdrawn requests

A request that was answered or closed on the computer needs no note. An extension can drop a push only with the entitlement `com.apple.developer.usernotifications.filtering`, which Apple grants per team: the Account Holder submits [the request form](https://developer.apple.com/contact/request/notification-service). The project doesn't have it, so the app shows "Withdrawn: …". Once Apple grants it, do both in `project.yml` and run `xcodegen`:

1. Add `com.apple.developer.usernotifications.filtering: true` to the NotificationService target's entitlements.
2. Set `BKFiltersNotifications: true` in its Info.plist properties.

A disconnect stays visible either way.

## Pairing

1. On a Mac that owns the JetKVM, BlitzKVM shows a pairing code (Settings › Approvals › Pair iPhone…), valid for 5 minutes.
2. On the iPhone: Requests › Pair JetKVM, or Settings › Paired JetKVMs › +. Scan or paste the code; opening a `blitzkvm-pair:` link (the Camera app) leads to the same sheet. Check the JetKVM's name, name this iPhone, and Pair.
3. The app enrolls through the relay, asks to send notifications, and waits. The owner's Mac shows the iPhone's name and admits it by signing a new roster, which arrives in the iPhone's outbox. The iPhone accepts its first roster only from the owner whose code it scanned.
4. The app registers its push token with the relay.

A JetKVM without a relay can't be paired with an iPhone; the app says so. Removing a JetKVM in the app forgets it and the passwords of its computers here, and takes this iPhone's push tokens off its relay. The iPhone stays an approver until an owner removes it on their Mac.

### Apple Watch

`BlitzKVMWatch` is an approver of its own, embedded in the iPhone app: its own keys, its own place in the roster and its own way to the relay. It enrolls with the platform `ios`, since the broker and the remote Mac know only `ios` and `macos`. The iPhone scans a second pairing code (Paired JetKVMs › Add Apple Watch, shown once the Watch has the app) and hands it over through WatchConnectivity; then steps 3 and on are the same, without a push token.

It approves only what needs no password, after `deviceOwnerAuthenticationWithWristDetection`: unlocked and on the wrist, or its passcode. It says Approved only once the JetKVM does: the relay takes an answer also when the JetKVM is away. It registers its notification actions only once an owner admitted it, since from then on iOS no longer runs them on the iPhone. **Not tried on a real Watch yet:** forwarded notifications, the wrist check, and whether the Secure Enclave key then signs without asking for the passcode. The simulator has none of the three.

## Approving

One Face ID per approval: the app evaluates an `LAContext`, then uses it for the Secure Enclave's presence key, which signs the approval, and for the vault key when a password goes with it. Both keys need the Face ID enrolled now (`.biometryCurrentSet`). Enrolling another face ends them: Settings › Reset Keys…, then pair again.

Passwords are stored per computer and kind (Mac, 1Password) in `SecretVault`, after a Face ID, in Settings or when a request first asks for one. "Approve for 10 minutes" appears only when the request allows it.

The app asks the relay on launch, on returning to the foreground and on a notification tap, and while it is open: every 3 seconds with a request open, until the JetKVM says how it ended (an approved unlock is still being typed, and its "done" comes without a push), every 4 over a session, every 10 in the request list.

## Layout

| Path | What it is |
|---|---|
| `project.yml` | XcodeGen spec of `BlitzKVM.xcodeproj` |
| `Config/` | `Base.xcconfig` (shared settings, version), `Local.xcconfig.example` (the signing team) |
| `BlitzKVM/` | The app: `App/` (entry point, app delegate), `Model/` (approver session, relay transport, pairing, notifications, demo), `Views/` (SwiftUI; `Views/Review/` is the request's review) |
| `BlitzKVM/Remote/` | Remote control: `RemoteSession` (one session, from the tap to the last frame), `RemotePointer` and `RemoteKeyboard` (what fingers and keys mean), `StageView` (the picture and raw touches), `KeyCapture` (iOS's keyboard, dictation, a connected keyboard), `SessionView` and its parts, `Computers` and `Login` (saved computers, their passwords) |
| `Engine/`, `scripts/` | The engine's C header and its build |
| `NotificationService/` | The extension that turns the relay's generic alert into the request's text |
| `Shared/` | Compiled into both: identifiers, push parsing, the notification's text |
| `BlitzKVMWatch/` | The Apple Watch app; it also compiles `Shared/`, `PairingCode.swift` and `RelayTransport.swift` |
| `BlitzKVMTests/` | Unit tests: pointer, keyboard, saved computers and the attacks on their passwords, notification text, pairing codes, the approver session without a network |
| [`apple/ApprovalKit`](../apple/ApprovalKit) | The approval protocol, the relay's endpoints, and how a request reads (`ApprovalSummary`), shared with the Mac app |
| [`apple/RemoteControlKit`](../apple/RemoteControlKit) | Gestures, zoom, `SessionLayout`, typing tables |
