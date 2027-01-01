# blitzkvm-remote

The target side of BlitzKVM's remote approvals ([`approval/PROTOCOL.md`](../approval/PROTOCOL.md)): what runs on the Mac a JetKVM controls, so that `sudo`, a script's question, a 1Password prompt, a macOS password dialog or the lock screen can be approved from the owner's iPhone or Mac while nobody sits at it. The broker on the JetKVM (firmware D20, `approval/broker`) carries the asks to the approvers. For screen asks it also presses keys and clicks through the JetKVM's USB keyboard and pointer, the only input the remote Mac gets.

**Contents:** [Rules](#rules) · [Threat model](#threat-model) · [Build and test](#build-and-test) · [Run it without installing](#run-it-without-installing) · [How a build reaches a remote Mac](#how-a-build-reaches-a-remote-mac) · [Logs](#logs) · Reference: [Pieces](#pieces), [Files](#files), [How it works](#how-it-works), [1Password's prompt](#1passwords-prompt), [The scenario matrix](#the-scenario-matrix)

## Rules

Mandatory, on top of the [repository's](../README.md#rules-for-contributors-and-agents):

- **No API that makes macOS ask for a permission.** It needs no Accessibility, Screen Recording, Automation or Input Monitoring: the agent reads only what macOS gives any app (NSWorkspace, window owners, bounds and opacity without names, display bounds, the input source's layout data), and the daemon reads secure input and the lock state from the IORegistry (`IOConsoleUsers`) and checks code signatures. `SourcesTests` fails when a source uses an API that would ask (`AXUIElement`, `CGEventPost`, Apple Events, screen capture).
- **Nothing may tell a password or its length.** No log line, note or error says how many characters were typed or erased, and an ask's title stays out of the daemon's line for a new ask, since a command line can hold a secret.
- **Click only on the approved prompt, and never a third time on its button.** Once it went, the next prompt in its place could take the click.
- **A change to the files an update stages reaches installed daemons too late.** A daemon takes an order only with exactly the files it knows (`MaintainOrder.updateFiles`). A seventh file makes every daemon out there refuse the update, and the app shows that refusal instead of falling back to the password. The list is also in `macos/Makefile` (`REMOTE_FILES`).
- **The protocol is shared.** Change `approval/PROTOCOL.md`, Go and Swift together. Daemon and broker are updated separately, so each must work with an older other side.
- **The click points exist twice:** `OnePassword` in `Facts.swift` and the test rig's `annotate.go`. A test of the [rig](../tools/approvals-rig/README.md) fails when they differ.

## Threat model

- A user-level process can request (`confirm`, sudo through PAM), never approve: only a decision signed by an approver in the daemon's roster, for the daemon's own ask, within its time, counts.
- The broker is checked too: the daemon verifies the request around its ask (the broker's signature and a byte-identical ask) and each decision itself.
- Typing happens only on evidence root checked right before each step: the process holding secure input, identified by its code signature (1Password's Developer ID, Apple's SecurityAgent or loginwindow), and the lock state; window facts count only from an agent signed like the daemon.
- While the broker types a secret, the daemon reads secure input itself every 20 ms and aborts the step the moment the holder or the lock changes; it erases what the broker reports typed only while that field still has the keyboard.
- The PAM module runs only a binary that root owns in directories only root can change, and falls back to the password on anything but a verified approval.
- Updates and removal need no password: an owner [orders them](#updates-and-removal), and the daemon checks the order and every file itself.
- Not covered: the first install (and an update or removal that has to take the [password path](#how-a-build-reaches-a-remote-mac)). The app runs `install.sh` and `uninstall.sh` over clipboard sync's SSH login, as the user, with `/usr/bin/sudo -k -S` and the Mac password on stdin; the user's login shell starts that command and reads its startup files (`~/.zshenv`) first. Anything already running as that user can change those files, or the key's line in `~/.ssh/authorized_keys`, and so read the password or swap the target key the owner signs. Install on a Mac whose user account you trust, as you would type the password there yourself.

## Build and test

From the repository root:

```sh
make -C remote test          # Swift tests, the PAM harness, sh -n/shellcheck/plutil on install/ (half a minute)
make -C remote test-matrix   # the screen scenarios with a sweep of 20 000 random prompts
make -C remote               # release build in remote/build/, signed
make approvals-rig-test      # the confirm scenarios end to end with remote/build's daemon in user mode (a minute)
```

No test touches a real window, keyboard or device, and none needs root. The test rig's [real runs](../tools/approvals-rig/README.md) do need a JetKVM and a remote Mac, and the owner's go-ahead.

**Signing:** `make -C remote` takes the login keychain's first "Developer ID Application" identity, or `SIGN_IDENTITY=…`, and signs ad hoc without one. The daemon trusts only an agent with its own Team ID, and takes update orders only for files with that Team ID. An ad hoc build therefore has neither: `sudo` and `confirm` work, screen asks need `--insecure-agent` (tests only), and an update needs the password.

## Run it without installing

With `--user-mode` the daemon runs as you, without root, and keeps its state and socket in `~/Library/Application Support/BlitzKVM/Remote` or in `--state DIR`. Keep that path short, since the socket lives in it. `--link HOST:PORT` names the broker, for example the emulator's (`go run ./test/emulator-serve serve --approvals`, link at `127.0.0.1:4023`):

```sh
cd remote/build
./blitzkvm-remote daemon --user-mode --state /tmp/bkr --print-identity              # makes the target key
./blitzkvm-remote daemon --user-mode --state /tmp/bkr --install-roster genesis.json
./blitzkvm-remote daemon --user-mode --state /tmp/bkr --link 127.0.0.1:4023 &
./blitzkvm-remote confirm "Deploy to staging?" --grant --user-mode --state /tmp/bkr
```

`genesis.json` is a roster that names this target and the emulator's broker, signed by one of its owners. No command makes one: the rig's end-to-end tests do (`testOwner.genesis` in `tools/approvals-rig/rig/harness_test.go`), and `TestConfirmAgainstTheRealDaemon` there runs these four steps. Start from that test when you need a broker, an approver and the real daemon together.

User mode can't show `sudo` approvals (the daemon takes them from a root process only) or updates by order (they run as a system launchd job). The PAM module has its own harness (`make -C remote/pam test`), and `MaintainTests` cover the orders.

## How a build reaches a remote Mac

The remote side ships inside the Mac app and has no release or version of its own:

1. `make -C macos app` builds `remote/` with the app's signing identity and bundles the six files in `Contents/Resources/Remote`. When that build fails, it only warns and makes an app that can't install approvals: look for `bundling the remote side of approvals` in its output.
2. The Mac app's [release](../docs/RELEASING.md) carries it to users.
3. **Updating the app doesn't update the remote Macs.** On each, the owner picks Device Settings › Remote Computer › Approvals › Reinstall on (computer)…. Nothing shows that an installed remote side is older than the app, so say in the release notes when users should reinstall.

What Reinstall does depends on the daemon that is installed:

| Installed daemon | Reinstall |
|---|---|
| Connected, signed by the app's team | Updates itself on the owner's signed order: one Touch ID, no password |
| Connected, signed by another team, ad hoc, or from before orders | Falls back to the password path: the stored Mac password over SSH, and the remote Mac's `sudo` asks the approvers once. Without a stored password it says to store one in Settings › Approvals |
| Not connected | The password path, asking for the password if none is stored |

**An older signing team:** BlitzKVM changed Developer ID teams with 0.5.3. A daemon from 0.5.2 or older refuses newer files (`… isn't signed like this daemon`), so its first update takes the password path. The same happens between your own build and a release when their teams differ, in both directions.

Before a remote Mac gets a build of yours, ask the owner (repository rules). Both ways keep the target key. An order also leaves the roster, `link.json` and the presence or absence of `sudo` approvals as they are; the password path writes all three again.

### The first install

Over clipboard sync's login, with the Mac password (`RemoteInstall.swift`):

1. The app uploads the files as the user into a new directory `/tmp/blitzkvm-remote.XXXXXX`.
2. As root, `install.sh --identity STAGE` installs the binary and prints `{"id":…,"key":…}`.
3. The owner signs a roster that names this target. One computer per JetKVM: a new one replaces the last.
4. As root, `install.sh STAGE` installs the rest. Where `/usr/local` or `/usr/local/lib` isn't root's alone, the app runs it again with `--no-sudo`, which leaves `sudo` approvals out.

Each root step runs with stdin closed after `sudo` read the password, copies only plain files (no symlinks) into a directory only root can change, and checks their hashes there. `install.sh` checks that the PAM module is a 64-bit Mach-O bundle before it adds the `sudo_local` line. `uninstall.sh` reverses all of it, the target key and the logs included.

While `install.sh` changes things it sets a flag (`maintenance`) that makes the PAM module step aside. After a failed install the flag stays, and `sudo` asks for the password until an install succeeds.

### Updates and removal

An installed daemon updates and removes itself on an owner's order:

1. The app stages the files as the user (as for an install) and signs a `maintain` order with its owner key (one Touch ID): the broker and target, `update` or `remove`, a nonce, the time, the staging directory and each file's SHA-256 (all six for an update, `uninstall.sh` for a removal). `blitzkvm-remote maintain` hands it to the daemon over the local socket.
2. The daemon takes it only from an owner in its own roster, signed with that owner's presence key, for this target, within 60 s of its clock, and once (nonce). It copies each named file (a plain file, no link) into a new directory only root can change, checks its hash there, and checks that the new `blitzkvm-remote` and `pam_blitzkvm.so` are signed with its own Team ID and identifiers. A daemon without a Developer ID takes no orders. A removal stages no binary, so the team doesn't matter for it.
3. It writes `running` to `maintain.status` and starts a launchd job of its own (`xyz.scio.blitzkvm.remote.maintain`), so its own restart doesn't stop the job. The job runs `install.sh --update` (keeps the roster, link.json and whether sudo approvals are installed) or `uninstall.sh` from that directory, then writes `done` or `failed: …` to `maintain.status` (a removal leaves no state directory) and appends its output to the log.

The app reads `maintain.status` for two minutes to report the outcome.

## Logs

Both files are root's alone (0600) and are emptied past 5 MB: `remote-agent.log` as it grows, `remote.log` only when the daemon starts. No line holds a password the JetKVM types (the daemon never has one).

For requests covered by a grant, the daemon logs the kind, user ID and anchor PID. Older versions logged the question or full sudo command and the anchor's name. Reinstall the remote side on each Mac to get the fix. Treat old entries in `remote.log` and the unified log as sensitive. The update leaves them in place.

- **`remote.log`** (the daemon): every ask with what it is for (`onepassword <id> is for prompt 81 (pid 7000) 400×346 at 552,301`), how it ended (approved or denied by whom, expired, withdrawn, refused by the JetKVM with its reason), and each step of an approval with what the daemon saw: `onepassword <id>: click on the button (77,40 from the bottom right) at 323,306 in window … on 1504×948`, `answered 0.3 s after the click`, and on a failure the note the approver gets with the evidence it was decided on (console user, lock, who has secure input, the agent's windows). Reasons for not asking, once a minute each: a 1Password window at the prompt's layer that has no prompt's shape or is transparent, a window that looks like 1Password's but isn't its app by signature (also a 1Password helper with another identifier), a prompt that isn't wholly on the main display or is behind the lock screen, two dialogs at once, a dialog that shows while another process has secure input, no agent or no key map. Once an hour while a failed install's maintenance flag keeps sudo approvals off (`sudo approvals are off: …`).
- **`remote-agent.log`** (the agent's lines, written by the daemon, since the agent runs as the user; 60 lines in 10 s at most): the windows, display and input source it reports whenever they change, a loop that stalled (`stalled for 1.4 s`), facts that took long to read, 1Password started, an app that couldn't be brought back.

To find out why an approval went wrong, read the ask's lines in `remote.log` by its id (the JetKVM's `getApprovalsState` lists the same ids), then the agent's lines around that time.

## Pieces

| Path | What it is |
|---|---|
| `blitzkvm-remote/` | Swift package, one binary with five modes. `Sources/RemoteCore` holds all logic (unit tested); `Sources/blitzkvm-remote` holds the modes and the agent's AppKit calls. Uses `apple/ApprovalKit` for the protocol's types. |
| `pam/` | `pam_blitzkvm.so` (C, no crypto, no JSON) and a test harness that needs neither root nor sudo. |
| `install/` | `install.sh`, `uninstall.sh` and the two launchd plists. The BlitzKVM app uploads them and runs the scripts as root. |

Modes of `blitzkvm-remote`:

- **`daemon`** (root LaunchDaemon `xyz.scio.blitzkvm.remote`): holds the target key (`target.key`, 0600) and the roster, keeps the link to the broker (`[fe80::…%enX]:4023`, the interface found by its MAC `02:4a:4b:00:00:02`, the address from `link.json`; it reconnects after 1 to 30 s), serves the local socket `/var/run/blitzkvm-remote.sock`, signs asks, checks every decision itself with `VerifiedRequest.verify` against its own roster, and drives the screen for approved screen asks. It takes an agent only when the agent's signature has the daemon's own Team ID and the identifier `xyz.scio.blitzkvm.remote`; a daemon without a Developer ID trusts no agent, so screen asks are unavailable, unless `--insecure-agent` (tests only, logged as a warning) says otherwise. `--print-identity` and `--install-roster FILE` are the installer's one-shot actions.
- **`agent`** (LaunchAgent `xyz.scio.blitzkvm.remote.agent`, Aqua sessions): reports what the session shows, twice a second and only when it changed, and at once when the daemon asks: the frontmost app, windows at layer 101 and 1Password's at layer 3 (owner, bounds, opacity, and when it first saw the window's number since it last saw it missing: `firstSeen`, on its own clock) and SecurityAgent's windows, the main display's size, the input source and its key map, Caps Lock, and whether a key went down in the last 2 s. Brings an app back to the front when the daemon asks. With `KeepOnePasswordRunning` set in its user defaults (domain `xyz.scio.blitzkvm.remote`; Keep 1Password Running in Device Settings › Remote Computer › Approvals sets it over SSH, no sudo), it opens 1Password again in the background a few seconds after it quits, at most every 30 s, and only the app whose signature is 1Password's (checked off its main thread: the check reads the whole app, and a refresh the agent doesn't answer within half a second holds up a click). Its log lines go to the daemon, which writes them to `remote-agent.log` ([Logs](#logs)).
- **`confirm "QUESTION" [--grant] [--timeout 120] [--detail TEXT]`**: for scripts and agents. Prints `BlitzKVM: approve on your iPhone or Mac (code 47)…` to stderr; exits 0 approved, 1 denied, 2 no answer or unavailable. The installer's `maintenance` flag doesn't stop it (the daemon answers it); when the daemon can't be reached and a failed install left the flag, it says so too.
- **`pam --user U --service S --tty T --pid P`**: run by the PAM module inside sudo. Lines it prints reach the terminal; exit 0 only on a verified approval, 3 at once while the installer's `maintenance` flag exists. Once no install is running any more (`maintain.status` says the install failed after the flag was set, or the flag is older than 15 minutes), it first prints `BlitzKVM: approvals are off since an update failed on <date>; reinstall them in BlitzKVM's Device Settings`, and the daemon logs the same once an hour: the flag keeps approvals off until an install succeeds.
- **`maintain < ORDER`**: hands an owner's signed [update or removal order](#updates-and-removal) to the daemon; the BlitzKVM app runs it as the user over clipboard sync's login. Exits 0 once the daemon runs the order, 1 when it refused it (the line says why), 2 when it takes no orders.

## Files

| Where | What |
|---|---|
| `/Library/Application Support/BlitzKVM/Remote/` | `blitzkvm-remote`, `target.key`, `roster.json`, `link.json`, `maintenance` (installer only), `maintain.status` (the last order's outcome) |
| `/usr/local/lib/pam/pam_blitzkvm.so`, `/etc/pam.d/sudo_local` | sudo approvals (`install.sh --no-sudo` leaves them out) |
| `/Library/LaunchDaemons/xyz.scio.blitzkvm.remote.plist`, `/Library/LaunchAgents/xyz.scio.blitzkvm.remote.agent.plist` | launchd jobs |
| `/Library/Logs/BlitzKVM/remote.log`, `remote-agent.log` | the daemon's log and the agent's ([Logs](#logs)); both also log to the unified log (subsystem `xyz.scio.blitzkvm.remote`) |

## How it works

**sudo:** `/etc/pam.d/sudo_local` starts with `auth sufficient /usr/local/lib/pam/pam_blitzkvm.so`. The module runs `blitzkvm-remote pam` with sudo's pid; the daemon accepts a `pam` request only from a root peer (`LOCAL_PEERCRED`), builds the requester chain from that pid (at most 8 processes: name, path, arguments, signer), titles the ask with sudo's command line, and waits up to 120 s (the module gives `blitzkvm-remote pam` 130 s, which gives up after 125 s).

**Grants:** an approval "for 10 minutes" of a `sudo` or `confirm` ask lets the same user, under the same anchor, from the same terminal (tty) and audit session, skip asking for that kind for 10 minutes. The anchor is the nearest ancestor that isn't a shell or wrapper (`zsh`, `sudo`, `env`, `sshd`…), by pid and start time. Terminal emulators and multiplexers (Terminal, iTerm2, Ghostty, WezTerm, Alacritty, kitty, Warp, Hyper, tmux, screen, zellij) are never anchors, since every tab would share the grant: a chain that reaches one, or launchd, first isn't grantable and is approved once. So is one that reaches a host of many tenants' code first (an editor's extension host, an Electron app's plugin helper). A process counts as a wrapper only from a system or Homebrew directory, as it names itself. Grants live in memory only, and end when their approver leaves the roster.

**Screen asks**, acted on with steps after an approval:
- `onepassword`: a visible layer-101 window of a prompt's shape (400 points wide, 15 % either way, 294 to 520 high), wholly on the main display (the JetKVM's pointer reaches no other) and owned by a process signed by 1Password (Team ID `2BUA8C4S2C`), appears; the ask lives 60 s (1Password closes its prompt after about a minute). 1Password doesn't say who asked: the newest `op` run from a shell by a binary signed by 1Password appears in the detail as "Probably requested by: …", never as the ask's requester. An approval is for one prompt: the window number, its owner, its `firstSeen` (from an agent that sends it) and its frame as the ask showed it (within 2 points). A window that moved or changed its size since, or one under the same number that the agent saw go and come back, is another prompt: nothing is clicked, and it is asked for itself. What is clicked and typed: [1Password's prompt](#1passwords-prompt).
- `securityagent`: secure input is held by Apple's SecurityAgent while exactly one of its dialog windows shows (a window someone can see, large enough for a password field), for the console user. The ask says only that (which app opened the dialog isn't known). It is bound to that window, or, if the agent showed none yet when it went out, to the first one the agent shows while it is alone; another dialog in its place, or a second one, withdraws it. An approval for an ask that was never bound types nothing. Approved: the Mac password, Return, and it took the password only when the agent says the dialog's window is gone and its process doesn't hold the keyboard without a dialog up, and that stays so for 1 s (after a wrong password the dialog shakes and stays, and secure input may leave it for a moment). Without the agent's word after Return the approver hears that it can't be told.
- `unlock`: an approver asked to unlock, and the screen is locked (secure input, if held, by loginwindow) for the console user the request was made for. Approved: a Shift tap to wake, the password once loginwindow holds secure input, Return, and the lock must go (root's read of the lock state, not the field letting go of the keyboard).

**What is asked, and when again:** a prompt is asked for once, when the agent reports it. It is asked for again only:

- after 2, 5, 15, then every 30 s when the broker refused it for a reason that may pass (`clock`, `busy`, `expired`, `internal`) or it couldn't go out; at most three more times when an older broker refused it without a code;
- once more when its approval failed for a technical reason while the prompt is still up (a refused step, a silent agent, a dropped link, a moved prompt, a request or decision that didn't check out; not a wrong password);
- after the link came back, if it was still open.

A denied or expired one, and one the broker refused for good (`skew`, `target`, `off`, `duplicate`, `invalid`), is never asked for again. A `rejected` for an ask that was decided already is logged and changes nothing. `securityagent` and `unlock` asks need an agent with a key map: without one the password couldn't be typed, so nothing is asked.

**Requests and decisions that don't check out** approve nothing and end the ask at once: the requester hears why (sudo then asks for the password), and the broker gets `done` with `ok: false` and `request refused: …` or `decision refused: …` as its note, so it frees the request and the session's input without waiting out its minute. After a sudo or confirm approval it took, the daemon sends `done` with `ok: true`.

**Acting on an approval:** before every step the daemon reads evidence from that moment, its own console read and the agent's facts, and gives up when the screen isn't what was approved.

- The agent has half a second to answer, and one that misses a look is asked again for 2 s.
- A click goes only on the approved prompt, where the ask showed it: same window number, `firstSeen`, frame and owner, whose signature is checked again. After it the daemon looks every 50 ms, so a prompt that goes and another that comes into its window are told apart.
- The broker types a secret character by character and reports how many it typed (`typed`). On any change of the secure-input holder or the lock the daemon sends `abort`, erases exactly that many if the field still has the keyboard, and fails the request. Secrets are padded, so their length isn't known before, and numbers in the broker's reasons become `#` in notes and logs.
- Waits end after 2 s for a prompt to go, 5 s for a password to be taken, 1 s for a dialog to stay gone, 3 s for the lock screen's field and 10 s for the unlock. No step starts later than 50 s after the approval: the broker takes steps for a minute.
- An undecided screen ask is withdrawn when its prompt has been gone for 2 s.

**Display safety:** everything from processes that goes into an ask's title or detail, or to a terminal (arguments, paths, names, the confirm question, the broker's reasons), shows control characters as escapes (`\n`, `\t`, `\x1b`), bidi controls as `\u{202E}`, shell-quotes arguments with spaces or quotes, and marks truncation with `…(truncated)`.

**Local socket:** at most 32 user connections at once (root's, the PAM module's client, always get through), each closed if it says nothing for 5 s or sends a second line, at most 3 open asks and 8 asks a minute per user. A `pam` request's user is the one sudo names, looked up by name.

Asks wait 120 s (the protocol's longest), 1Password's 60 s; `confirm --timeout` takes 10 to 120 s.

**Key map:** for every character the active input source's keys type (printable ASCII, and what a layout has beyond it: ü, ß, €), the plainest strokes (`UCKeyTranslate` with no modifier, Shift, Option, Shift+Option; a character only a dead key types is the dead key, then Space), as HID usages for the JetKVM's keyboard. A password with a character the input source has no key for (é on a U.S. keyboard) can't be typed: the JetKVM says so before it types anything. On a keyboard macOS treats as ISO, the usages of the two keys it swaps (§ and `) swap too. The daemon drops a map from the agent unless every entry is one character typed by one or two character strokes (usages 0x04–0x27, 0x2C–0x38 or 0x64, with Shift and Option at most), the broker's `wire.CharStroke`.

## 1Password's prompt

Measured on the remote Mac, and what the daemon does with it. The numbers live in `OnePassword` (`Facts.swift`), the steps in `ScreenDriver.swift`.

- **The prompt** is a panel that sizes its window to its content (measured on macOS 27.3 with 1Password 8.12.50): 325 points high for the CLI with one line of text, 21 more per line, 44 more for the SSH agent (it has an "approve for all applications" checkbox), 56 more while 1Password is locked (a password field above the buttons). Unlocked prompts were seen at 325, 346, 390 and 395 points, locked ones at 393, 402, 426 and 446: the two interleave, so no height tells them apart.
- **Locked or not** is decided once, when the prompt is first seen. A locked prompt's field takes the keyboard as the prompt shows; an unlocked prompt has no field. macOS names the app in front as secure input's holder then, not 1Password, so what counts is that some process has held secure input only since about when the prompt came (or longer, for a height nearer to a locked prompt's: 1Password's own lock screen may have had it). A prompt of exactly a measured locked height, with no measured unlocked one within 2 points, counts as locked too, should its field have lost the keyboard before anyone looked. Only a locked prompt's ask takes 1Password's password.
- **Unlocked:** a click on the default button (77 points from the right, 40 from the bottom; then 61, where a 1Password from before may have it), and never a third click: once the approved prompt went, another one in its window could take it. Never a Return, and never a password.
- **Locked:** the password goes into the prompt's own field only. If a password field has the keyboard and a key went down in the last 2 s, someone may be typing a password: nothing is clicked until they stopped (after 4 s nothing is done, and the prompt is asked for again). The agent brings 1Password to the front (within 1.5 s), since only there is its secure input under its own name; the app in front before gets the front back at the end. Then two clicks tell the prompt's field from every other: after one on its title nobody may hold secure input (that takes the keyboard from the prompt's field and from 1Password's main window alike; the title is clicked once more when 1Password took the keyboard again, as it does when it had no main window open and opens one, locked, on coming to the front; a stuck one, or another app's, stays, and nothing is typed), after one on its field (80 points from the right, 104 from the bottom, clear of the checkbox's place) 1Password must hold it, by its signature and in front, each for 0.15 s without a break. Password and Return are sent only while that holds and the prompt is the approved one, in its place and shape, and the only one up; while the password is typed the daemon watches secure input (a field gives it up when its app goes to the back). 1Password took the password when the prompt goes. Given a wrong one it moves the prompt from layer 101 to layer 3 and keeps it there, so the agent reports 1Password's windows at that layer too: a prompt there hasn't gone.

What the window facts can't tell: 1Password reusing the approved prompt's window for its next prompt in the same place, with no gap the agent sees (it looks every 50 ms after a click, and twice a second otherwise). At most two clicks on the button per approval bound what that can cost.

## The scenario matrix

What an approval does on the screen is tested without hardware and without waiting, on a simulated clock:

- **`ScreenMatrixTests`** drives the screen driver against `SimScreen.swift`: a remote Mac, its agent and the JetKVM's broker. A wait moves the clock, a click takes the firmware's 240 ms, a stroke 50 ms, the agent its latency. The models of 1Password's prompt, the password dialog and the lock screen are written from what was measured, and each click is hit-tested against them in window coordinates when the button goes down, so a wrong inset fails. Display sizes, prompt places, prompts that move or are replaced, other apps taking the keyboard, slow or absent agents, key maps and a failing link are all varied. Every case checks where each click landed, exactly which strokes went out, the approver's note, the log line and the time against `ScreenMatrixTests.Budget`.
- **`Sim.violations`** holds the rules for all cases: no click outside a prompt's opaque panel, no Return and no character while no checked process has secure input, and none while 1Password has it but another app is in front (the keys would go there).
- **`RealPromptTests`** replays the prompts a remote Mac showed, with their places and heights from its log.
- **`DaemonMatrixTests`** runs the daemon (`DaemonHarness.swift`) against a fake broker and a test agent: what is asked and when again, what isn't, how a dialog's ask is bound and withdrawn, a failed install's flag, and the log line for each.
- **`AgentTests`** runs the agent's loop against that daemon: facts on change and on request, its log file, and an answer within half a second while 1Password's signature is being checked.
- **`make -C remote test-matrix`** (`BLITZKVM_APPROVALS_MATRIX=1`) adds 20 000 prompts of random size and place on random displays, locked or not whatever their height.

When you measure something new on a remote Mac, put it into `SimScreen.swift` first: it names what is still an assumption (a prompt of three lines, a first click that only brings 1Password to the front).
