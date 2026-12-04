package rig

import (
	"fmt"
	"strings"
)

// Commands builds what the rig runs on the remote Mac. Every command is
// here, so a reader sees all the rig does there: it starts its own
// triggers, reads state, quits and starts 1Password, and removes its own
// files. It never signals or types into anything else.
type Commands struct {
	// RemoteBin is blitzkvm-remote on the remote Mac.
	RemoteBin string
	// ConfirmExtra are more arguments for `confirm` (tests: --user-mode).
	ConfirmExtra string
	// Op is the 1Password CLI's path there ("" until the preflight found it).
	Op string
	// OpSubcommand is what triggers 1Password: "vault list" (the default), or
	// "whoami", which on 1Password CLI 2 only reports a session: it fails at
	// once ("account is not signed in") and raises no prompt.
	// Nothing else: the rig never reads an item.
	OpSubcommand string
}

// DefaultRemoteBin is where the installer puts blitzkvm-remote.
const DefaultRemoteBin = "/Library/Application Support/BlitzKVM/Remote/blitzkvm-remote"

// Names of the commands (the report shows them, tests' fake remote
// dispatches on them).
const (
	CmdPreflight      = "preflight"
	CmdConfirm        = "confirm"
	CmdSudo           = "sudo"
	CmdSudoGrant      = "sudo-grant"
	CmdOp             = "op"
	CmdStopOp         = "op-stop"
	CmdOpRunning      = "op-running"
	CmdOnePassword    = "1password-running"
	CmdQuitOnePass    = "1password-quit"
	CmdStartOnePass   = "1password-start"
	CmdKeepRead       = "keep-running-read"
	CmdKeepWrite      = "keep-running-write"
	CmdScreenLocked   = "screen-locked"
	CmdWorkDir        = "work-dir"
	CmdPutFile        = "put-file"
	CmdOpenInTerminal = "open-in-terminal"
	CmdReadFile       = "read-file"
	CmdKillPidFile    = "kill-pid-file"
	CmdRemoveFiles    = "remove-files"
	CmdCollectLogs    = "collect-logs"
)

// The remote side's switch for Keep 1Password Running (RemoteCore's
// OnePassword.keepRunningDomain and keepRunningKey).
const (
	keepDomain = "xyz.scio.blitzkvm.remote"
	keepKey    = "KeepOnePasswordRunning"
)

// Where the remote daemon and its agent log.
const (
	remoteLog      = "/Library/Logs/BlitzKVM/remote.log"
	remoteAgentLog = "/Library/Logs/BlitzKVM/remote-agent.log"
)

// ValidOpSubcommand reports whether sub is one the rig may run.
func ValidOpSubcommand(sub string) bool { return sub == "whoami" || sub == "vault list" }

// Preflight reads what the scenarios' preconditions need, one key=value
// per line.
func (c Commands) Preflight() Cmd {
	script := `echo user=$(/usr/bin/id -un)
echo console=$(/usr/bin/stat -f %Su /dev/console)
echo macos=$(/usr/bin/sw_vers -productVersion)
if [ -x ` + shellQuote(c.RemoteBin) + ` ]; then echo remote=yes; else echo remote=no; fi
if /usr/bin/grep -q pam_blitzkvm /etc/pam.d/sudo_local 2>/dev/null; then echo sudo=yes; else echo sudo=no; fi
for p in ` + shellQuote(c.Op) + ` "$(command -v op 2>/dev/null)" /opt/homebrew/bin/op /usr/local/bin/op; do
  if [ -n "$p" ] && [ -x "$p" ]; then echo op=$p; break; fi
done
if [ -x /usr/bin/awk ]; then echo awk=yes; else echo awk=no; fi
`
	return Cmd{Name: CmdPreflight, Script: script}
}

// Confirm asks with blitzkvm-remote confirm: exit 0 approved, 1 denied, 2
// no answer or unavailable.
func (c Commands) Confirm(question string, timeout int) Cmd {
	script := fmt.Sprintf("%s confirm %s --timeout %d", shellQuote(c.RemoteBin), shellQuote(question), timeout)
	if c.ConfirmExtra != "" {
		script += " " + c.ConfirmExtra
	}
	return Cmd{Name: CmdConfirm, Script: script, PTY: true,
		Args: map[string]string{"question": question, "timeout": fmt.Sprint(timeout)}}
}

// SudoTitle is the request's title for Sudo(marker): sudo's command line.
func SudoTitle(marker string) string { return "sudo /usr/bin/true " + marker }

// Sudo runs a harmless sudo that has to ask: -k drops sudo's own cached
// approval first, and true ignores the marker that names this run's ask.
func (c Commands) Sudo(marker string) Cmd {
	return Cmd{Name: CmdSudo, Script: "/usr/bin/sudo -k; /usr/bin/sudo /usr/bin/true " + marker, PTY: true,
		Args: map[string]string{"marker": marker}}
}

// Markers SudoGrant prints.
const (
	GrantFirstExit  = "RIG-FIRST-EXIT="
	GrantSecond     = "RIG-SECOND"
	GrantSecondExit = "RIG-SECOND-EXIT="
)

// SudoGrant runs two sudos under one awk. A grant belongs to the nearest
// ancestor that isn't a shell or wrapper; over SSH there is none (sudo ←
// sh ← sshd ← launchd), so the ask wouldn't be grantable. awk is that
// ancestor here, for both sudos.
func (c Commands) SudoGrant(first, second string) Cmd {
	program := fmt.Sprintf(`BEGIN { system("/usr/bin/sudo -k; /usr/bin/sudo /usr/bin/true %s; echo %s$?"); `+
		`system("echo %s; /usr/bin/sudo -k; /usr/bin/sudo /usr/bin/true %s; echo %s$?") }`,
		first, GrantFirstExit, GrantSecond, second, GrantSecondExit)
	return Cmd{Name: CmdSudoGrant, Script: "/usr/bin/awk " + shellQuote(program), PTY: true,
		Args: map[string]string{"first": first, "second": second}}
}

// OpArgv is the op command line as the remote daemon's ask names it.
func (c Commands) OpArgv() string { return c.Op + " " + c.OpSubcommand }

// Lines OpTrigger prints: op's pid once its script wrote it, and op's exit
// status as its script wrote it to the exit file.
const (
	OpPidLine  = "RIG-OP-PID="
	OpExitLine = "RIG-OP-EXIT="
	opErrLine  = "RIG-OP-ERROR: "
)

// opScriptLimit is how long the op script lets op run before it ends it
// itself, whatever happens to the rig (s): longer than a scenario waits
// for op (detect, picture, typing, 1Password closing its prompt).
const opScriptLimit = 150

// opLaunch starts the op script at path in the background of the SSH
// command, detached from its terminal and its output (nohup: a cut
// connection doesn't end it; the script's watchdog and the trigger's trap
// do), so the trigger can wait for the exit file meanwhile.
func opLaunch(path string) string {
	return "/usr/bin/nohup /bin/sh " + shellQuote(path) + " </dev/null >/dev/null 2>&1 &"
}

// OpTrigger raises 1Password's prompt with the rig's op script (OpScript at
// path, in the rig's folder dir). It starts the script over SSH, in the
// background (opLaunch): `op vault list` started over plain SSH raises
// 1Password's Authorize prompt (seen on macOS 27.2.1, 1Password CLI 2.42),
// and the same op started in Terminal raised none. It then waits for the
// exit file, prints OpPidLine and OpExitLine and exits with op's status.
// Interrupted or cut off, it ends op through the pid file first: op is the
// rig's own process, and no other op is touched. Nothing here scripts an
// app or sends Apple Events.
func (c Commands) OpTrigger(path, dir string) Cmd {
	pidFile, exitFile := dir+"/"+opPidFile, dir+"/"+opExitFile
	wait := opScriptLimit + 10
	script := `pidf=` + shellQuote(pidFile) + `; exitf=` + shellQuote(exitFile) + `
stop() { [ -s "$exitf" ] || { pid=$(/bin/cat "$pidf" 2>/dev/null) && [ -n "$pid" ] && kill "$pid" 2>/dev/null; }; }
trap stop INT
trap 'stop; exit 129' HUP TERM
[ -r ` + shellQuote(path) + ` ] || { echo "` + opErrLine + `the op script isn't there"; exit 125; }
` + opLaunch(path) + `
i=0; shown=
while [ ! -s "$exitf" ] && [ $i -lt ` + fmt.Sprint(wait*5) + ` ]; do
  if [ -z "$shown" ] && [ -s "$pidf" ]; then shown=1; echo "` + OpPidLine + `$(/bin/cat "$pidf")"; fi
  sleep 0.2; i=$((i+1))
done
[ -s "$exitf" ] || { echo "` + opErrLine + `no exit status within ` + fmt.Sprint(wait) + ` s"; exit 124; }
# An op that ends at once may beat the first look.
[ -n "$shown" ] || ! [ -s "$pidf" ] || echo "` + OpPidLine + `$(/bin/cat "$pidf")"
status=$(/bin/cat "$exitf")
echo "` + OpExitLine + `$status"
exit "$status"`
	return Cmd{Name: CmdOp, Script: script, PTY: true,
		Args: map[string]string{"path": path, "pidFile": pidFile, "exitFile": exitFile}}
}

// StopOp ends the rig's op through the pid file its script wrote, unless
// it already ended (its pid may be someone else's by then).
func (c Commands) StopOp(dir string) Cmd {
	pidFile, exitFile := dir+"/"+opPidFile, dir+"/"+opExitFile
	script := `[ -s ` + shellQuote(exitFile) + ` ] || { pid=$(/bin/cat ` + shellQuote(pidFile) + ` 2>/dev/null) && [ -n "$pid" ] && kill "$pid"; }`
	return Cmd{Name: CmdStopOp, Script: script, Args: map[string]string{"pidFile": pidFile, "exitFile": exitFile}}
}

// OpRunning lists op processes (anyone's) as "pid arguments": another
// one's prompt isn't the rig's to answer. `op daemon`, the background
// helper op starts itself and that outlives it (its parent is launchd),
// raises no prompt and isn't listed. ps shows another user's arguments
// only as "(op)": that op counts.
func (c Commands) OpRunning() Cmd {
	script := `set -f
for pid in $(/usr/bin/pgrep -x op); do
  args=$(/bin/ps -o args= -p "$pid" 2>/dev/null) || continue
  set -- $args
  if [ "$#" -eq 2 ] && [ "$2" = daemon ]; then continue; fi
  echo "$pid $args"
done
true`
	return Cmd{Name: CmdOpRunning, Script: script}
}

const pgrepOnePassword = `/usr/bin/pgrep -U "$(/usr/bin/id -u)" -x 1Password >/dev/null`

// OnePasswordRunning prints yes or no.
func (c Commands) OnePasswordRunning() Cmd {
	return Cmd{Name: CmdOnePassword, Script: "if " + pgrepOnePassword + "; then echo yes; else echo no; fi"}
}

// QuitOnePassword asks 1Password to quit (SIGTERM, the user's own process
// only) and waits up to 10 s; prints quit or running.
func (c Commands) QuitOnePassword() Cmd {
	script := `/usr/bin/pkill -U "$(/usr/bin/id -u)" -x 1Password
i=0
while ` + pgrepOnePassword + ` && [ $i -lt 50 ]; do sleep 0.2; i=$((i+1)); done
if ` + pgrepOnePassword + `; then echo running; else echo quit; fi`
	return Cmd{Name: CmdQuitOnePass, Script: script}
}

// StartOnePassword opens 1Password in the background (it starts locked)
// and waits up to 20 s; prints yes or no.
func (c Commands) StartOnePassword() Cmd {
	script := `/usr/bin/open -g -a 1Password
i=0
while ! ` + pgrepOnePassword + ` && [ $i -lt 100 ]; do sleep 0.2; i=$((i+1)); done
if ` + pgrepOnePassword + `; then echo yes; else echo no; fi`
	return Cmd{Name: CmdStartOnePass, Script: script}
}

// KeepRunningRead prints the switch: 1, 0 or unset.
func (c Commands) KeepRunningRead() Cmd {
	return Cmd{Name: CmdKeepRead, Script: fmt.Sprintf("/usr/bin/defaults read %s %s 2>/dev/null || echo unset", keepDomain, keepKey)}
}

// KeepRunningWrite sets the switch: "1", "0", or "unset" to remove it.
func (c Commands) KeepRunningWrite(value string) Cmd {
	script := fmt.Sprintf("/usr/bin/defaults delete %s %s 2>/dev/null; true", keepDomain, keepKey)
	switch value {
	case "1":
		script = fmt.Sprintf("/usr/bin/defaults write %s %s -bool true", keepDomain, keepKey)
	case "0":
		script = fmt.Sprintf("/usr/bin/defaults write %s %s -bool false", keepDomain, keepKey)
	}
	return Cmd{Name: CmdKeepWrite, Script: script, Args: map[string]string{"value": value}}
}

// ScreenLocked prints locked or unlocked, as the window server publishes
// it (what the remote daemon reads too).
func (c Commands) ScreenLocked() Cmd {
	return Cmd{Name: CmdScreenLocked,
		Script: "if /usr/sbin/ioreg -n Root -d1 -a | /usr/bin/grep -q CGSSessionScreenIsLocked; then echo locked; else echo unlocked; fi"}
}

// WorkDir makes the folder for the rig's files and prints its path.
func (c Commands) WorkDir() Cmd {
	return Cmd{Name: CmdWorkDir, Script: `/usr/bin/mktemp -d "${TMPDIR:-/tmp}/approvals-rig.XXXXXX"`}
}

// PutFile writes an executable file.
func (c Commands) PutFile(path string, content []byte) Cmd {
	return Cmd{Name: CmdPutFile, Script: "/bin/cat > " + shellQuote(path) + " && /bin/chmod 700 " + shellQuote(path),
		Stdin: content, Args: map[string]string{"path": path}}
}

// OpenInTerminal runs a .command file in the user's own session: Terminal
// opens a window for it, in the background. A process started over SSH
// can't show a password dialog; one started there can.
func (c Commands) OpenInTerminal(path string) Cmd {
	return Cmd{Name: CmdOpenInTerminal, Script: "/usr/bin/open -g -a Terminal " + shellQuote(path),
		Args: map[string]string{"path": path}}
}

// ReadFile prints a file; exit 1 while there is none.
func (c Commands) ReadFile(path string) Cmd {
	return Cmd{Name: CmdReadFile, Script: "/bin/cat " + shellQuote(path) + " 2>/dev/null", Args: map[string]string{"path": path}}
}

// KillPidFile ends the process whose pid a file of the rig's holds (its
// own osascript).
func (c Commands) KillPidFile(path string) Cmd {
	return Cmd{Name: CmdKillPidFile, Script: "pid=$(/bin/cat " + shellQuote(path) + ` 2>/dev/null) && [ -n "$pid" ] && kill "$pid"`,
		Args: map[string]string{"path": path}}
}

// RemoveFiles removes the rig's files by name and then, when dir is given,
// its folder, which goes only when empty: nothing is removed recursively.
func (c Commands) RemoveFiles(dir string, files []string) Cmd {
	script := ""
	for _, f := range files {
		script += "/bin/rm -f " + shellQuote(f) + "; "
	}
	if dir != "" {
		script += "/bin/rmdir " + shellQuote(dir)
	} else {
		script += "true"
	}
	return Cmd{Name: CmdRemoveFiles, Script: script, Args: map[string]string{"dir": dir, "files": strings.Join(files, "\n")}}
}

// LogsTitle is the title of the sudo request CollectLogs raises.
func LogsTitle(marker string) string {
	return fmt.Sprintf("sudo /usr/bin/env RIG=%s /usr/bin/tail -n 20000 %s %s", marker, remoteLog, remoteAgentLog)
}

// CollectLogs reads the remote daemon's logs, which are root's: a sudo
// like any other, which the rig approves itself. env carries the marker
// that names the ask as this run's.
func (c Commands) CollectLogs(marker string) Cmd {
	return Cmd{Name: CmdCollectLogs, PTY: true, Args: map[string]string{"marker": marker},
		Script: fmt.Sprintf("/usr/bin/sudo -k; /usr/bin/sudo /usr/bin/env RIG=%s /usr/bin/tail -n 20000 %s %s", marker, remoteLog, remoteAgentLog)}
}

// DialogDone is the file the dialog script writes osascript's exit status to.
const (
	dialogPidFile  = "dialog.pid"
	dialogExitFile = "dialog.exit"
	lockExitFile   = "lock.exit"
	opPidFile      = "op.pid"
	opExitFile     = "op.exit"
)

// closeOwnWindow is the tail of a .command script: once its shell is gone
// (Terminal asks before it closes a window with a running process), it
// closes the window the script ran in, found by the title the script set.
// Terminal closing its own window: no other app is scripted.
func closeOwnWindow(title string) string {
	apple := fmt.Sprintf(`tell application "Terminal" to close (every window whose name contains "%s")`, title)
	return "/usr/bin/nohup /bin/sh -c " + shellQuote("sleep 1; /usr/bin/osascript -e "+shellQuote(apple)) + " >/dev/null 2>&1 &\n"
}

// DialogScript raises one macOS password dialog, harmlessly: osascript
// asks for administrator privileges to run `true`. The dialog goes when
// the rig ends that osascript, and by itself after 100 s whatever happens
// to the rig.
func DialogScript(dir, title string) []byte {
	return []byte(`#!/bin/sh
# approvals-rig: raises one macOS password dialog for a test. Safe to delete.
printf '\033]0;%s\007' ` + shellQuote(title) + `
dir=` + shellQuote(dir) + `
/usr/bin/osascript -e 'do shell script "true" with administrator privileges' >/dev/null 2>&1 &
pid=$!
echo $pid > "$dir/` + dialogPidFile + `"
( sleep 100; kill $pid 2>/dev/null ) &
watchdog=$!
wait $pid
echo $? > "$dir/` + dialogExitFile + `"
kill $watchdog 2>/dev/null
` + closeOwnWindow(title) + `exit 0
`)
}

// OpScript runs the rig's op once. OpTrigger starts it over SSH, in the
// background, without a terminal; op reaches the 1Password app from there
// as long as the user is logged in at the screen. The output is discarded
// on the remote Mac: nothing of the account reaches the rig. A sh writes
// its own pid and then becomes op (exec), so the pid file names op itself
// and op's parent is the script's shell, where the remote daemon looks for
// the op behind a prompt. A watchdog ends op after opScriptLimit s
// whatever happens to the rig; it looks every second, so nothing of the
// script outlives op by more than that. It scripts no app (no osascript):
// over SSH that raises a privacy prompt on the remote Mac that takes the
// focus. title is unused: the script has no window.
func (c Commands) OpScript(dir, _ string) []byte {
	return []byte(`#!/bin/sh
# approvals-rig: runs one ` + "`op " + c.OpSubcommand + "`" + ` for a test, output discarded. Safe to delete.
dir=` + shellQuote(dir) + `
(
  i=0
  while [ ! -s "$dir/` + opExitFile + `" ] && [ $i -lt ` + fmt.Sprint(opScriptLimit) + ` ]; do sleep 1; i=$((i+1)); done
  [ -s "$dir/` + opExitFile + `" ] || { pid=$(/bin/cat "$dir/` + opPidFile + `" 2>/dev/null) && [ -n "$pid" ] && kill "$pid" 2>/dev/null; }
) &
watchdog=$!
/bin/sh -c 'echo $$ > "$0"; exec "$@"' "$dir/` + opPidFile + `" ` + shellQuote(c.Op) + " " + c.OpSubcommand + ` >/dev/null 2>&1
echo $? > "$dir/` + opExitFile + `"
wait $watchdog
exit 0
`)
}

// LockScript locks the screen from the user's own session, with the call
// the menu bar's Lock Screen makes. JavaScript for Automation only loads
// the framework and calls it: no app is scripted.
func LockScript(dir, title string) []byte {
	js := `ObjC.import("Foundation"); ` +
		`$.NSBundle.bundleWithPath("/System/Library/PrivateFrameworks/login.framework").load; ` +
		`ObjC.bindFunction("SACLockScreenImmediate", ["int", []]); $.SACLockScreenImmediate();`
	return []byte(`#!/bin/sh
# approvals-rig: locks the screen for a test. Safe to delete.
printf '\033]0;%s\007' ` + shellQuote(title) + `
/usr/bin/osascript -l JavaScript -e ` + shellQuote(js) + ` >/dev/null 2>&1
echo $? > ` + shellQuote(dir+"/"+lockExitFile) + `
` + closeOwnWindow(title) + `exit 0
`)
}
