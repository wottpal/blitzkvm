# BlitzKVM for macOS

## Commands

Run them from the repository root.

| Command | Does |
|---|---|
| `make -C macos app` | Builds and signs `macos/build/BlitzKVM.app`; a signed build is also copied to `~/Downloads` |
| `make -C macos firmware` | Bundles the firmware builds Device Settings installs, pinned by SHA-256 in `macos/Support/Firmware.json`: the BlitzKVM build from `FORK_BINARY` (default: `bin/jetkvm_app` of a [wottpal/kvm](https://github.com/wottpal/kvm) clone next to this repository), and JetKVM's own release from its GitHub release (downloaded once into `macos/build/firmware-cache`). `make app` runs it; a build whose binary is missing is left out |
| `make -C macos licenses` | Assembles `macos/build/licenses/Licenses.txt` (BlitzKVM › Licenses…): BlitzKVM's license, FSR's, the Go standard library's and every Go module the helper links (from the module cache), and the bundled firmware's GPL-2.0 with its source links, libopus, LVGL and BoringSSL. `make app` runs it |
| `make -C macos test` | Swift unit tests |
| `make -C macos selftest` | End to end: the app against the emulator (video, injected input, helper crash recovery) |
| `make -C macos selftest-extras` | End to end over http and https: virtual media (upload, mount, eject, delete), serial console, address probing with certificate pins |
| `make -C macos selftest-stalls` | End to end with the BlitzKVM firmware's keyframe policy: the picture may stand still no longer than a link stall, and resumes once a hidden window is shown |
| `make -C macos selftest-fullscreen` | End to end with Match Window in full screen (takes over the screen for about 20 s): the screens go off and the window shrinks as on macOS's placeholder display, then they come back; the window must fill its screen again, and the remote display must keep its mode throughout |
| `make -C macos selftest-agents` | Agent connections end to end against emulated JetKVMs: tokens and their roles, the Keychain, the MCP server, broken connections, revoking |
| `make -C macos selftest-refresh` | End to end with firmware D13's still refresh: region refreshes after typing pauses, none while typing, a full refresh after a long pause; a view-only window leaves refreshes to the device |
| `make -C macos selftest-audio` | End to end with the emulator's tone, played at zero volume: the BlitzKVM firmware's Opus in a window that turns the device's audio on (once, then reconnects), JetKVM firmware's PCMU in a view-only window, and nothing from a device whose audio is off; view-only never changes the setting |
| `make -C macos selftest-roaming` | End to end with one device at two addresses (two emulators, one device ID): the window starts at the preferred address while it is down, moves to the other, moves back once the preferred one answers, and away again once it stops (about 45 s) |
| `make -C macos selftest-update` | The updater end to end, maintainers only (it signs with the update key from the keychain): an older copy installs a newer one from a local signed appcast when it quits; an archive changed after signing is refused |
| `make -C macos run DEVICE=jetkvm.local` | Builds and opens the app connected to a device |
| `make -C macos install` | Copies the app to `/Applications` |
| `make -C macos notarize` | Notarizes with the Xcode account and staples; leaves `macos/build/BlitzKVM.zip` (see [Signing and distribution](#signing-and-distribution)) |
| `make -C macos release NOTES=notes.md` | Notarizes HEAD and publishes it as the latest GitHub release with a signed appcast, which installed apps pick up (see [Releases and updates](../docs/RELEASING.md)) |

### Checks by what you changed

- When you edit `macos/Sources/JetKVMCore`, run `make -C macos test`.
- When you edit `macos/Sources/BlitzKVM`, `pkg/engineipc` or engine commands, run `make -C macos selftest` and `make -C macos selftest-extras`. If you touched video, the decoder or keyframe handling, also run `make -C macos selftest-stalls`; if you touched still refreshes (`RefreshPlanner`, `StillRefresh`, input or frame handling), `make -C macos selftest-refresh`; if you touched audio (`AudioPlayer`, `AudioJitterBuffer`, `pkg/client/audio.go`, `pkg/session/audio.go`), `make -C macos selftest-audio`; if you touched address roaming (`AddressRoaming`, the window's `roam`, address probing), `make -C macos selftest-roaming`; if you touched Match Window, full screen or how the window follows this Mac's screens (`DisplayFollower`, `matchRemoteToWindow`, `fillFullScreen`), `make -C macos selftest-fullscreen`.
- When you touch updates (`Updater.swift`, the `SU…` keys in `Info.plist.in`, Sparkle's version, `scripts/release.sh`), run `make -C macos selftest-update`.
- When you add or update a Go module the helper links, or bump a bundled firmware build, run `make -C macos licenses` and check that it succeeds (it fails on a module without a license file).

A passing self-test prints a JSON report and ends with `selftest passed: …`. Any other ending is a failure.

## Signing and distribution

`make -C macos app` signs with a "Developer ID Application" identity from the login keychain. It prefers the team that signed `/Applications/BlitzKVM.app` and otherwise uses the first available identity. This keeps Accessibility permission stable across rebuilds. Signed builds use the hardened runtime and a secure timestamp. Without a Developer ID the build uses ad hoc signing, which can reset permissions on every rebuild. Override with `SIGN_IDENTITY="…"`. Set `COPY_TO=` (empty) to skip the `~/Downloads` copy.

`make -C macos notarize` notarizes with the Apple ID signed into Xcode (Settings → Accounts) for the selected signing team. It needs no app-specific password or API key. `macos/scripts/notarize.sh` wraps the signed app in a minimal Xcode archive, uploads it with `xcodebuild -exportArchive`, and waits until Apple has processed it (usually a few minutes). It then fetches the stapled app with `xcodebuild -exportNotarizedApp` and leaves `macos/build/BlitzKVM.zip`, also copied to `~/Downloads`. Notarizing publishes the build to Apple, so only do it when the owner asks for a shareable build.

The app shows its licenses under BlitzKVM › Licenses…, assembled at build time (`make -C macos licenses`); the bundled firmware builds are GPL-2.0, and that window links their source.

## Command-line options

Also used by the self-tests:

| Option | Meaning |
|---|---|
| `--device <address>` | Connect to an address instead of showing the device library. Self-tests also take a list (`a,b`, most preferred first): the window starts at the first and roams only between those |
| `--view-only` | Never send keyboard or mouse input |
| `--scale actualSize\|fit\|pixelExact\|integer\|matchWindow`, `--match-scale 1.5`, `--match-refresh 60\|auto`, `--scaling-filter lanczos`, `--local-pointer hidden\|dot\|arrow`, `--profile mac\|pc`, `--window-size 1280x720`, `--full-screen` | View and input overrides |
| `--selftest <seconds>` and `--crash-engine-after`, `--inject-input`, `--exercise-extras`, `--snapshot <png>`, `--hide-after <seconds>`, `--max-freeze-ms <ms>`, `--set-quality-after 4:low,9:maximum`, `--toggle-status-bar-after <seconds>`, `--shrink-full-screen-after <seconds>`, `--type-pauses`, `--expect-audio opus\|pcmu\|none` | Self-test mode (prints JSON, exits 0 on success). The window floats above other windows and never captures your own keyboard or pointer; only `--inject-input` and `--type-pauses` (typing bursts, then checks the still refreshes) send input. A device the self-test makes up shows at Actual Size unless `--scale` says otherwise. `--shrink-full-screen-after` (with `--full-screen --scale matchWindow`) plays a closed MacBook whose monitor sleeps and wakes. Self-tests play no audio, except with `--expect-audio`, which plays it at zero volume and fails unless it came in that codec (or none came). The window's number is logged (`selftest: window number N`) for `screencapture -l N` |
| `--setup check\|install-tailscale\|login\|restart\|install-firmware[=blitzkvm\|stock]\|password=<new password>\|change-password=<new password>\|remove-password\|browser-access=off\|on\|clipboard\|clipboard-on\|clipboard-off\|clipboard-remove\|clipboard-roundtrip\|tab=general\|remotecomputer\|jetkvm\|snapshot=<png>`, `--setup-snapshot <png>`, `--wake` | With `--selftest`: opens Device Settings at its JetKVM tab, runs the actions (several, comma-separated, in turn), and reports the states (`setup`, `setupOK`); the snapshot renders the sheet (`snapshot=` between two actions; `tab=` switches its tab first). `clipboard-roundtrip` puts a token on this Mac's clipboard, types a command on the remote Mac that appends `-back` to its clipboard (its frontmost window must be a shell prompt) and waits for the result here (`clipboardRoundtrip`). `--wake` wakes the target once connected (no keystrokes) |
| `--latency-probe <samples>` | Measures input-to-photon latency against `tools/latency-probe/latency.html` on the target (prints JSON, exits). Like a self-test, its window floats, lets the pointer pass through, and leaves the library and update checks alone; it reads a saved device's password |
| `--quality auto\|minimal\|low\|balanced\|high\|maximum` | Automatic stream quality or a fixed level for this window |
| `mcp [--connection <name>]` | The MCP server for an agent connection (default: `blitzkvm`) on standard input and output, without a window. The app needn't run. Agents start it; see [AI agents](../docs/GUIDE.md#ai-agents) |
| `--open agents-demo`, `--snapshot-agents <dir>` | The agent screens with sample data, live or as PNGs, to work on them without a JetKVM |
| `--open settings\|licenses\|devices` | Opens Settings, Licenses or the Devices window (the welcome screen on first launch) at launch and logs its window number (`opened settings: window number N`) |
| `--open approval-panel`, `--snapshot-approval-panel <dir>` | The approval panel with sample requests and a menu of them (no JetKVM, no approvals, no update checks), to work on the panel; the second writes every sample as a PNG (2x, light and dark) without opening a window, and exits |

Environment: `BLITZKVM_FOLDER` replaces `~/Library/Application Support/BlitzKVM` (and the keychain service of agents' tokens), to test the whole app beside your own. `JETKVM_DEVICE` and `JETKVM_PASSWORD` stand in for `--device` and a password. `BLITZKVM_UPDATE_FEED` replaces the update feed (`SUFeedURL`), to test a release before publishing it. `BLITZKVM_DEBUG_BLACKHOLE=period:duration` (seconds) makes the helper drop all session traffic for `duration` every `period`, to reproduce network hiccups. `BLITZKVM_IMPAIR` runs the session's traffic through a model of a slow link, both ways (`pkg/netimpair`): a profile (`lte`, `lte-congested`, `wifi-hotel`, `derp`), settings (`rate=4mbit,queue=1s,delay=40ms,jitter=5ms,loss=1%,burst=3,outage-every=20s,outage=200ms-800ms`, or `trace=<Mahimahi file>` for the rate), or a profile with overrides (`lte,loss=1%`). The helper logs what the link did when the session ends; `BLITZKVM_BENCH=60s go test -run TestSlowLinkBenchmark ./pkg/emulator` runs the session with automatic quality through each profile, against the emulator's model of the patched encoder (`BLITZKVM_BENCH_CONTENT=desktop|scroll|motion`). `BLITZKVM_ENGINE` points at a helper binary for development. `BLITZKVM_STUN_SERVERS` (space-separated `stun:` URLs) replaces the STUN servers of the direct path; an unreachable one (`stun:192.0.2.1:3478`) tests the fallback to Tailscale. `BLITZKVM_LOG_LEVEL` (error, warn, info, debug, trace) sets Go logging in the helper.

Where things live:

- Device library: `~/Library/Application Support/BlitzKVM/devices.json`.
- Passwords: the login keychain, service `xyz.scio.blitzkvm`, account = the device's ID (the entry's UUID until the ID is learned on first connect).
- SSH keys: `~/Library/Application Support/BlitzKVM/SSH/`, `id_ed25519` for installs on the device and `clipboard_ed25519` for clipboard sync with remote Macs.
- Logs: `~/Library/Logs/BlitzKVM/app.log` holds app messages and each helper's stderr. For remote approvals it says when a request came, how it ended (after how long, on which approver, with the JetKVM's note) and why one was dropped. The JetKVM's `/userdata/jetkvm/last.log` has one line per step of a request (`approvals: req <id> …`, never a secret; BlitzKVM firmware after 0.5.10-fork.1), and the remote Mac has `/Library/Logs/BlitzKVM/remote.log` (the daemon) and `remote-agent.log` (its agent), both for root only.
- Update settings: the app's user defaults (`xyz.scio.blitzkvm`, Sparkle's `SU…` keys).
- AI agents: connections, the IDs of their tokens and tokens still to revoke in `~/Library/Application Support/BlitzKVM/agents.json`; the tokens in the login keychain, service `xyz.scio.blitzkvm.agents`.
- Remote approvals: paired JetKVMs and their rosters in `~/Library/Application Support/BlitzKVM/approvals.json`; this Mac's approver keys (Secure Enclave key references and the seal key) in the login keychain, service `xyz.scio.blitzkvm.approvals`; passwords for the JetKVM to type in the same keychain under `xyz.scio.blitzkvm.approvals.vault`, sealed to a Secure Enclave key that needs Touch ID or the Mac's password. On the JetKVM: `/userdata/jetkvm/approvals/` (broker key, roster). On the remote Mac: `/Library/Application Support/BlitzKVM/Remote/` (daemon, its key and roster), `/usr/local/lib/pam/pam_blitzkvm.so` and one line in `/etc/pam.d/sudo_local`.

## Troubleshooting

- **`external macro implementation type 'SwiftUIMacros…' could not be found`:** you ran `swift build` with the Command Line Tools. Build through `make -C macos …`, which selects Xcode.
- **The picture stands still while the status bar still shows frames arriving:** something waited for a keyframe without asking for one. Every wait asks for a keyframe and normally ends within tens of milliseconds. `app.log` names each wait and how long it lasted (`video resumed at a keyframe after …`), and a watchdog logs `video watchdog: …` if frames arrive but none decode or reach the screen.
- **Emulator-backed tests time out in ICE:** set `ICELoopbackOnly: true` on both the emulator config and the client or session config.
- **`make generate-check` fails right after editing:** expected. It requires a clean tree; commit first or run the other `check` steps directly.
- **Screenshots of app windows come out empty or fail:** the capturing process needs Screen Recording permission.
- **staticcheck:** not used. It cannot read go1.27 export data yet.
