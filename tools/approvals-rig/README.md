# approvals-rig

An end-to-end test runner for BlitzKVM's [remote approvals](../../README.md#remote-approvals) on real hardware: a JetKVM in front of a Mac. It triggers harmless requests on the remote Mac, answers them as an approver of its own, and records what happened, so a failure ("the click landed in the wrong place", "nothing was typed", "the prompt wasn't detected") becomes a case with times, statuses and pictures.

It is opt-in. Nothing in `make check` or a normal build runs it: the screen scenarios show prompts on the remote Mac's screen and let the JetKVM click and type there.

**Contents:** [What it does and never does](#what-it-does-and-never-does) · [Run it](#run-it) · [Scenarios](#scenarios) · [The report](#the-report) · [Tests without the rig](#tests-without-the-rig) · [Not verified until a real run](#not-verified-until-a-real-run) · [Code](#code)

## What it does and never does

- **It is its own approver.** `enroll` makes software keys in `~/Library/Application Support/BlitzKVM/TestRig/identity.json` (mode 0600) and joins through the normal pairing flow: an owner adds it with Touch ID. While it is on the roster, that key can approve sudo and confirm requests on the remote Mac and answer its screen prompts; only the file's permissions protect it. `leave` deletes the key. Revoke the approver in BlitzKVM › Settings › Approvals after the run.
- **It is never an owner.** The pairing sheet ticks "Also an owner" by default: untick it. `enroll` and `run` refuse to work as an owner.
- **It answers only its own requests.** A request counts as the rig's when its title carries the run's marker (confirm, sudo), when it names the rig as the one who asked (unlock), or when it was issued after the rig's trigger and names the rig's own `op` command (1Password). A password dialog is told by time alone. Every other request is recorded under "Requests that weren't the rig's" and never answered.
- **It has no password.** Where the JetKVM types one (1Password locked, a password dialog, the lock screen) the rig approves with the fixed string `approvals-rig-wrong-password`, at most once per kind per run. The request must fail, and the failure's note shows that the keys reached the right field. Any other failure is a finding.
- **It never reads a 1Password item.** The trigger is `op vault list` (or `op whoami`), with the output discarded on the remote Mac. `op whoami` only reports an existing session: it fails at once and raises no prompt, so it can't test anything.
- **Commands run over plain SSH** (`ssh user@host`, the owner's own keys and configuration), `op` included. What has to run in the user's GUI session (the password dialog, locking) runs from a script that SSH opens in Terminal there. Nothing the rig runs over SSH itself calls `osascript` or sends Apple Events: on the remote Mac that raises a privacy prompt that takes the focus. The rig never types through the KVM and never opens a KVM session, so an open BlitzKVM window keeps its session. It talks to the JetKVM only as an approver: the approver WebSocket, and the relay when the roster names one.
- **On the remote Mac** it starts its own triggers, reads state (`pgrep`, `ps`, `ioreg`, `defaults read`), quits and starts 1Password, sets the Keep 1Password Running switch (and puts it back), and copies small scripts (op's, the password dialog's, the lock's) and their pid and exit files into a folder of its own under `$TMPDIR`, which it removes. It signals only its own processes, through the pid files its scripts wrote (never `pkill op`: other people and agents use `op` on that Mac), and the user's 1Password when a scenario quits it. It removes nothing recursively, and never scripts another app over SSH. [`rig/commands.go`](rig/commands.go) holds every command.

## Run it

From the repository root. The remote Mac needs Remote Login on, the remote side of approvals installed, and its user logged in at the screen.

```sh
go build -o bin/approvals-rig ./tools/approvals-rig   # bin/ is ignored by git

# 1. In BlitzKVM › Settings › Approvals: Pair iPhone… (Touch ID). The sheet shows a QR code
#    and no text, so take a picture of it:
screencapture -i ~/Desktop/pairing.png
bin/approvals-rig enroll --pairing-image ~/Desktop/pairing.png --device http://192.168.1.40
#    The sheet lists "BlitzKVM test rig" under Asking to Join: compare the ID, untick
#    "Also an owner", click Add (Touch ID). A code lives 5 minutes; keep the sheet open.

# 2. Check, then run.
bin/approvals-rig status
bin/approvals-rig scenarios
bin/approvals-rig run --ssh alex@192.168.1.40 --scenarios confirm-approve,sudo-approve
bin/approvals-rig run --ssh alex@192.168.1.40 --all --collect-logs

# 3. Afterwards.
bin/approvals-rig leave        # deletes the keys; then Revoke the approver in Settings › Approvals
```

| Subcommand | Does |
|---|---|
| `enroll --pairing CODE \| --pairing-image FILE [--name NAME] [--device URL] [--relay URL] [--timeout 5m]` | Makes keys, asks to join with the owner's pairing code (`blitzkvm-pair:…`; `--pairing -` reads it from standard input; `--pairing-image` reads the QR code from a picture with macOS's own detector, which needs Xcode's `swift`), waits until an owner added it, and checks that the roster lists it and not as an owner. `--device` is the JetKVM's address when the code names none. |
| `status` | Says whether it is enrolled, as whom, on which JetKVM and remote computer, and whether each channel (direct, relay) is up. Exit 1 when it isn't usable. |
| `run --ssh user@host (--scenarios a,b,c \| --all) [--out DIR] [--repeat N] [--pause-between] [--collect-logs]` | Runs the scenarios in the order given (lock-screen always last) and writes the report. Exit 1 when a scenario failed. More flags: `--remote-bin`, `--op`, `--op-subcommand`, `--target`, `--asks-per-minute`, `--device`, `--relay`. |
| `leave` | Deletes the keys and says how to revoke the approver. |
| `scenarios` | Lists the scenarios. |

`--dir` (all subcommands) names another folder for the keys.

`run` details:
- **Pacing.** The remote side allows a user 8 asks a minute, which everything else on that Mac shares. The rig raises at most 5 (`--asks-per-minute`), so a full run takes a quarter of an hour.
- **Ctrl-C** stops the run, puts back what it changed (below) and still writes the report.
- **Put back at the end:** the Keep 1Password Running switch as it was; 1Password running again if it ran at the start (a 1Password that just started is locked: the run leaves it locked); the rig's files removed.
- **`--collect-logs`** reads `/Library/Logs/BlitzKVM/remote.log` and `remote-agent.log` for the run's time. They are root's: the rig runs `sudo tail` over SSH and approves that sudo itself, a request like any other.
- **Different display sizes.** The rig doesn't change the remote display. Every result records the display size its request's evidence gave. `--repeat 2 --pause-between` waits for Return before the second run, to resize the Match Window meanwhile; or run twice and compare the two reports.

## Scenarios

| ID | Trigger | The rig answers | Expected |
|---|---|---|---|
| `confirm-approve`, `confirm-deny`, `confirm-expire` | `blitzkvm-remote confirm` (the last with `--timeout 10`) | approve, deny, nothing | `done` and exit 0; `denied` and exit 1; `expired` and exit 2 |
| `five-confirms` | five confirms at once | approve each one offered | three offered and approved, two refused at once (three open asks per user) |
| `sudo-approve`, `sudo-deny` | `sudo -k; sudo /usr/bin/true MARKER` in a terminal | approve, deny | `done` and exit 0; `denied`, then sudo asks for the password and the rig presses Ctrl-C there |
| `sudo-grant` | two such sudos under one `awk` | approve for 10 minutes | the second sudo succeeds without a request |
| `op-unlocked` | `op vault list` from the op script, started over SSH in the background | approve | `done`, note "authorized", `op` exits 0 (its exit file). Skipped when 1Password is locked: unlock it by hand first |
| `two-at-once` | the op script, then a confirm while the prompt is open | approve the confirm, then the prompt | both end `done`, `op` exits 0 (its exit file) |
| `op-not-running` | quit 1Password, switch off, the op script | deny, if a prompt is offered | `op` fails without a prompt (its exit file says not 0), or it starts 1Password, whose locked prompt is offered |
| `op-keep-running` | switch on, quit 1Password, wait, the op script | deny | the agent starts 1Password again; the prompt asks for 1Password's password |
| `op-locked` | quit and start 1Password, the op script | approve with the wrong password | `failed`, note "…didn't take the password" |
| `password-dialog` | a script in the user's session: `osascript -e 'do shell script "true" with administrator privileges'` | approve with the wrong password | `failed`, note "…was the password right?" |
| `lock-screen` | lock the screen, then the rig's own signed unlock request | approve with the wrong password | `failed`, note "…was the password right?"; the Mac stays locked |

A scenario whose precondition can't be established is reported as skipped with the reason, never as passed.

Notes:
- **`sudo-grant` needs `awk`.** A grant belongs to the nearest ancestor that isn't a shell or wrapper. Over SSH there is none (sudo ← sh ← sshd ← launchd), so the ask isn't grantable; `awk` is that ancestor for both sudos.
- **`op` runs over SSH, in the background.** A real run (macOS 27.2.1, 1Password CLI 2.42.0) showed: `op vault list` started over plain SSH raises 1Password's Authorize prompt, and the remote daemon sent its request within a second; the same command started from a `.command` file in Terminal raised no prompt in 60 s. (`op whoami` fails at once with "account is not signed in" from anywhere: it only reports a session and never prompts. That, not SSH, was behind the earlier move to Terminal.) So the rig copies the op script (`op-N.sh`) and its SSH command starts it with `/usr/bin/nohup /bin/sh SCRIPT </dev/null >/dev/null 2>&1 &`. The script runs `/path/to/op vault list >/dev/null 2>&1` (a `sh` that writes its pid to `op.pid` and then becomes `op`, so `op`'s parent is the script's shell), writes `op`'s exit status to `op.exit` and ends `op` itself after 150 s. The SSH command waits for `op.exit` and exits with that status; the scenarios read `op`'s exit status from there. Nothing on this path opens Terminal or calls `osascript`. The rig answers only a request whose detail names its exact command (`Probably requested by: /path/to/op vault list,`).
- **"Another op" skips the 1Password scenarios:** any process named `op` (`pgrep -x op`, anyone's) except `op daemon`, the background helper `op` starts itself and that stays after it (its parent is launchd; it raises no prompt). Only an `op` whose arguments are exactly `daemon` is left out; one whose arguments `ps` can't show (another user's, shown as `(op)`) counts. The skip names each one's pid and arguments.
- **After a 1Password prompt nobody authorized,** the rig waits for 1Password to close it (about a minute), which ends its `op`. It touches nothing on the screen. An `op` that outlasts 90 s is stopped through its pid file (the rig's own process; nothing is signaled once `op.exit` exists, as the pid may be someone else's by then). If the rig's SSH connection drops or the rig is interrupted, the waiting SSH command ends `op` the same way.
- **The password dialog** runs through `open -g -a Terminal SCRIPT.command`, because a process started over SSH can't show one. The rig ends the dialog by ending its own `osascript`; the script also ends it by itself after 100 s, and then closes its own Terminal window.
- **Locking** uses the same route with a JavaScript for Automation one-liner that calls `SACLockScreenImmediate` (the menu bar's Lock Screen). If the screen doesn't lock, the scenario is skipped: lock by hand (⌃⌘Q) and run `--scenarios lock-screen`.
- **A picture after each screen scenario.** The rig asks a confirm of its own and denies it once its picture came ("screen-check" in the report), so the screen after the cleanup is on record.

## The report

`--out DIR`, by default a new folder in `~/Backups/blitzkvm/approvals-rig/`. A folder inside a git repository is refused: a report holds addresses and pictures of the screen. Files are mode 0600.

- **`index.html`:** one page that needs nothing else (styles, script and pictures are in it). A summary table (scenario, result, the three times, total, display size, note), then per scenario its checks, each request, what the rig did, the commands with their output, and the remote log's lines of that time. A click on a picture opens it large; ← and → step through all pictures.
- **`report.json`:** the same, for programs (`rig.Report`).
- **Pictures:** each request's JPEG as the JetKVM sent it, and for 1Password a `-marked` copy at twice the size with the reported window and the places the remote side clicks (the Authorize button for a one- and a two-line requester; for a locked prompt also the title and the password field) outlined. The click points mirror `OnePassword.buttonInsets` and `focusSpots` in RemoteCore's `Facts.swift`; a test fails when they differ.
- **`remote.log`, `remote-agent.log`:** with `--collect-logs`.

Per request, with millisecond times on this Mac's clock: the trigger (when its script started on the remote Mac); when the request came on each route; kind, title, detail, evidence (window, display, secure input, locked); the picture and its sizes; the decision; every status with its note; the final state; the command's exit status and duration.

| Time | From | To |
|---|---|---|
| Detect | trigger | request |
| Picture | trigger | picture of the screen |
| Act | decision | final state |
| Total | trigger | final state (includes the rig's wait for the picture, up to 8 s) |

The rig decides only after the picture came, so every record has one where the JetKVM takes one. The JetKVM takes one picture at a time: a request that comes while another's is taken gets none, and the rig then waits its 8 s in vain.

No key and no pairing token is in a report. The wrong password is, named as such.

## Tests without the rig

```sh
go test ./tools/approvals-rig/...     # unit tests, about a second (part of make test)
make approvals-rig-test               # the end-to-end tests, about a minute
```

The unit tests check every script with `sh -n`, check that nothing on the op path opens Terminal or calls `osascript`, run the op script and its SSH command on this Mac unchanged with a stand-in `op` (the background start, pid and exit files, the stop through the pid file; nothing opens), and run the "another op" listing against made-up processes (`op daemon` left out).

The end-to-end tests need `BLITZKVM_APPROVALS_RIG=1` (the make target sets it) and skip themselves otherwise. They use loopback only and open no window:

- **`TestRequesterScenarios`, `TestScreenScenarios`:** every scenario against the real broker in the emulator (`pkg/emulator`), a scripted target that speaks the host link and checks decisions as the daemon does, and a scripted remote Mac in place of SSH. They check outcomes, what the broker pressed (the click on the button's place, the wrong password three times and nothing else), what was put back, and the report.
- **`TestNegativeControls`:** what must fail, fails: a dialog that accepts the wrong password, a failure with another note, a locked 1Password (skipped, no click), another `op`'s prompt (not answered), an `op` whose exit file says 1 where 0 is expected, a stranger's sudo (never answered), an ask that can't be granted, a second wrong password, a screen that doesn't lock, an interrupted run, an owner's seat, a made-up or used pairing code.
- **`TestConfirmAgainstTheRealDaemon`, `TestCommandLine`:** the confirm scenarios with the real `blitzkvm-remote` daemon in user mode on this Mac (`make -C remote` builds it; skipped without), a relay, and the built `approvals-rig` driven through `enroll`, `status`, `run`, `leave` with an `ssh` that runs commands locally.
- **`TestReadQR`:** `--pairing-image` against a generated QR code.

`BLITZKVM_APPROVALS_RIG_OUT=DIR` keeps the tests' reports in `DIR` to look at.

To try the tool by hand without the rig: `go run ./test/emulator-serve --approvals --approvals-link 127.0.0.1:4023 --approvals-dir DIR`, BlitzKVM connected to `http://127.0.0.1:8080` as the owner, and `blitzkvm-remote daemon --user-mode` as in [`remote/README.md`](../../remote/README.md#build-and-test). `--remote-bin` then names a wrapper that adds `--user-mode --state DIR`.

## Not verified until a real run

The emulator's broker is the firmware's, so the protocol, the rig's approver, the scenarios' logic and the report are tested. What only a real Mac shows, the first run must confirm:

1. `ssh -tt` with a shared connection (ControlMaster) behaves as the tests' stand-in: output arrives line by line, Ctrl-C reaches sudo's password prompt, a cut connection ends the remote command.
2. `sudo` in an SSH terminal reaches the PAM module, and the request's title is exactly `sudo /usr/bin/true MARKER`.
3. Under `awk`, the sudo ask is grantable and the second sudo is covered (same tty and audit session).
4. `pkill -x 1Password` quits 1Password within 10 s, and `open -g -a 1Password` starts it locked.
5. `op` is found (`--op` otherwise). Seen on macOS 27.2.1 with 1Password CLI 2.42.0: `op vault list` over plain SSH raises the Authorize prompt (a 400×346 window at layer 101 from 1Password's pid) and the remote daemon sends its request within a second; from Terminal it raised none. Still to confirm: the same from the rig's op script, started in the background with `nohup`, and the prompt's detail reads `Probably requested by: /path/to/op vault list,` (the remote daemon takes the newest 1Password-signed `op` whose parents include a shell: here the script's `sh`). If it reads otherwise the rig answers nothing and says so. The same when the two Macs' clocks differ by more than 3 s: a screen request counts as the rig's only when the remote Mac issued it after the trigger.
6. What `op vault list` over SSH does while 1Password isn't running (fails at once, or starts it).
7. How long the agent takes to start 1Password again (the rig waits 50 s), and whether 4 s later the prompt comes up.
8. After a wrong password, 1Password closes its prompt within 90 s and `op` ends: `op.exit` appears and the trigger's `RIG-OP-EXIT=` line comes.
9. `open -g -a Terminal` runs the `.command` file without asking; the dialog takes the keyboard although Terminal opened in the background; ending `osascript` closes the dialog; the Terminal window closes itself (`tell application "Terminal" to close …` from inside Terminal, found by its title) without Terminal asking whether to end a running process.
10. `pgrep -x op` with `ps -o args=` lists the `op daemon` that `op` started as `op daemon` (or `/path/to/op daemon`), so it is left out, and the four 1Password scenarios that a first run skipped for it now run.
11. Stopping `op` through `op.pid` (`kill`, SIGTERM) ends it, and `op.exit` then says 143.
12. `SACLockScreenImmediate` from JavaScript for Automation locks the screen, and `ioreg` shows `CGSSessionScreenIsLocked`.
13. The remote log's lines start with an RFC 3339 time, and 20,000 lines cover a run.
14. The marked pictures: whether the outlines sit on the real window and button. That is the question the rig exists for.

## Code

| File | Holds |
|---|---|
| `main.go` | the command line |
| `rig/identity.go`, `rig/pairing.go`, `rig/enroll.go`, `rig/qr.swift` | the keys' file, the pairing code, joining |
| `rig/approver.go` | the approver: channels, rosters, requests, pictures, statuses, decisions |
| `rig/remote.go`, `rig/commands.go` | running commands (ssh, local) and every command the rig runs |
| `rig/engine.go`, `rig/scenarios.go` | the run and the scenarios |
| `rig/report.go`, `rig/report.html.tmpl`, `rig/annotate.go`, `rig/logs.go` | the report, the marked pictures, the remote logs |
