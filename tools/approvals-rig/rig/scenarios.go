package rig

import (
	"fmt"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/wottpal/blitzkvm/approval/wire"
)

const lockScreenID = "lock-screen"

// ScenarioIDs lists the scenarios in the order --all runs them: what needs
// 1Password unlocked before what quits it, and the lock screen last.
func ScenarioIDs() []string {
	var ids []string
	for _, s := range Scenarios() {
		ids = append(ids, s.ID)
	}
	return ids
}

// Scenarios are the tests the rig knows.
func Scenarios() []*Scenario {
	confirm := func(e *Env, marker string) Cmd { return e.cmd.Confirm(confirmQuestion(marker), 120) }
	sudo := func(e *Env, marker string) Cmd { return e.cmd.Sudo(marker) }
	onePassword := []Precondition{needConsole, needUnlocked, needOp, needNoOtherOp}
	return []*Scenario{
		{ID: "confirm-approve", Title: "confirm, approved",
			About: "blitzkvm-remote confirm asks; the rig approves; confirm must exit 0.",
			Pre:   []Precondition{needRemote},
			Simple: &Simple{Kind: wire.KindConfirm, Trigger: confirm, Title: confirmQuestion, Answer: "approve",
				WantState: "done", WantExit: 0}},
		{ID: "confirm-deny", Title: "confirm, denied",
			About: "blitzkvm-remote confirm asks; the rig denies; confirm must exit 1.",
			Pre:   []Precondition{needRemote},
			Simple: &Simple{Kind: wire.KindConfirm, Trigger: confirm, Title: confirmQuestion, Answer: "deny",
				WantState: "denied", WantExit: 1}},
		{ID: "confirm-expire", Title: "confirm, left to expire",
			About: "blitzkvm-remote confirm asks with its shortest lifetime; nobody answers; it must expire and exit 2.",
			Pre:   []Precondition{needRemote},
			Simple: &Simple{Kind: wire.KindConfirm, Title: confirmQuestion, WantState: "expired", WantExit: 2,
				Trigger: func(e *Env, marker string) Cmd {
					return e.cmd.Confirm(confirmQuestion(marker), e.cfg.Timing.ConfirmExpiry)
				}}},
		{ID: "five-confirms", Title: "five confirms at once",
			About: "Five confirms start together. The remote side allows a user three open asks: three must be offered and approved, the others refused at once.",
			Pre:   []Precondition{needRemote}, Run: fiveConfirms},
		{ID: "sudo-approve", Title: "sudo, approved",
			About: "sudo -k, then a harmless sudo in a terminal; the rig approves; sudo must exit 0.",
			Pre:   []Precondition{needSudo},
			Simple: &Simple{Kind: wire.KindSudo, Trigger: sudo, Title: SudoTitle, Answer: "approve",
				WantState: "done", WantExit: 0}},
		{ID: "sudo-deny", Title: "sudo, denied",
			About: "The rig denies the sudo; sudo then asks for the password in its terminal, and the rig presses Ctrl-C there.",
			Pre:   []Precondition{needSudo},
			Simple: &Simple{Kind: wire.KindSudo, Trigger: sudo, Title: SudoTitle, Answer: "deny",
				WantState: "denied", WantExit: -1, Interrupt: true}},
		{ID: "sudo-grant", Title: "sudo, allowed for 10 minutes",
			About: "The rig approves a sudo for 10 minutes; a second sudo from the same process (after sudo -k) must succeed without a request.",
			Pre:   []Precondition{needSudo, needAwk}, Run: sudoGrant},
		{ID: "op-unlocked", Title: "1Password unlocked: Authorize", Screen: true,
			About: "op, run by the rig's script over SSH in the background, raises 1Password's prompt; the rig approves; the JetKVM clicks Authorize; the prompt must go and op exit 0 (its script's exit file). 1Password must be unlocked: the rig can't unlock it.",
			Pre:   append(onePassword[:len(onePassword):len(onePassword)], needOnePasswordRunning), Run: opUnlocked},
		{ID: "two-at-once", Title: "a confirm while a 1Password prompt is open", Screen: true,
			About: "With 1Password's prompt open and its request pending, a confirm is asked and approved; then the 1Password request is answered.",
			Pre:   append(onePassword[:len(onePassword):len(onePassword)], needRemote, needOnePasswordRunning), Run: twoAtOnce},
		{ID: "op-not-running", Title: "1Password not running, Keep Running off", Screen: true,
			About: "The rig quits 1Password with Keep 1Password Running off and runs op: op fails without a prompt, or starts 1Password, whose locked prompt is offered (and denied here).",
			Pre:   onePassword, Run: opNotRunning},
		{ID: "op-keep-running", Title: "1Password quit, Keep Running on", Screen: true,
			About: "With Keep 1Password Running on, the rig quits 1Password: the remote agent must start it again, and op's prompt must then ask for 1Password's password (denied here).",
			Pre:   onePassword, Run: opKeepRunning},
		{ID: "op-locked", Title: "1Password locked: wrong password", Screen: true,
			About: "1Password is started again (it starts locked); op raises the prompt with the password field; the rig approves with the wrong password. The failure must say 1Password didn't take the password: the keys reached its field.",
			Pre:   onePassword, Run: opLocked},
		{ID: "password-dialog", Title: "macOS password dialog: wrong password", Screen: true,
			About: "A script in the user's session raises a password dialog (osascript, administrator privileges for `true`); the rig approves with the wrong password. The failure must ask whether the password was right: the keys reached the dialog.",
			Pre:   []Precondition{needConsole, needUnlocked}, Run: passwordDialog},
		{ID: lockScreenID, Title: "lock screen: wrong password", Screen: true,
			About: "The rig locks the remote Mac, asks it to raise an unlock request and approves with the wrong password. The failure must ask whether the password was right. The Mac stays locked.",
			Pre:   []Precondition{needConsole}, Run: lockScreen},
	}
}

func confirmQuestion(marker string) string { return marker + ": test request from the approvals rig" }

// MARK: Preconditions

func needRemote(e *Env, r *Result) string {
	if e.pre["remote"] != "yes" {
		return "blitzkvm-remote isn't installed on the remote Mac (" + e.cmd.RemoteBin + ")"
	}
	return ""
}

func needSudo(e *Env, r *Result) string {
	if e.pre["sudo"] != "yes" {
		return "sudo approvals aren't installed on the remote Mac (/etc/pam.d/sudo_local has no pam_blitzkvm line)"
	}
	return ""
}

func needAwk(e *Env, r *Result) string {
	if e.pre["awk"] != "yes" {
		return "/usr/bin/awk is missing on the remote Mac: without a parent process of its own, a sudo over SSH can't be granted"
	}
	return ""
}

// needConsole: the screen scenarios act in the SSH user's own session.
func needConsole(e *Env, r *Result) string {
	if e.pre["user"] == "" || e.pre["console"] != e.pre["user"] {
		return fmt.Sprintf("the SSH user (%s) isn't logged in at the remote Mac's screen (the console is %s's)", e.pre["user"], firstLine(e.pre["console"], "nobody"))
	}
	return ""
}

func needUnlocked(e *Env, r *Result) string {
	out, ok := e.util(r, e.cmd.ScreenLocked())
	switch {
	case !ok:
		return "the remote Mac's lock state couldn't be read"
	case out != "unlocked":
		return "the remote Mac's screen is locked: unlock it by hand, the rig has no password"
	}
	return ""
}

func needOp(e *Env, r *Result) string {
	switch {
	case !ValidOpSubcommand(e.cmd.OpSubcommand):
		return fmt.Sprintf("the rig runs only `op whoami` or `op vault list`, not `op %s`", e.cmd.OpSubcommand)
	case e.cmd.Op == "":
		return "the 1Password CLI (op) wasn't found on the remote Mac: pass --op PATH"
	}
	return ""
}

// needNoOtherOp: the remote side names the newest op as a prompt's
// probable requester. Another one's prompt isn't the rig's to answer.
func needNoOtherOp(e *Env, r *Result) string {
	out, ok := e.util(r, e.cmd.OpRunning())
	switch {
	case !ok:
		return "the remote Mac's processes couldn't be listed"
	case out != "":
		return "another op is running on the remote Mac (" + strings.Join(strings.Split(out, "\n"), "; ") + "): its prompt isn't the rig's to answer"
	}
	return ""
}

func needOnePasswordRunning(e *Env, r *Result) string {
	if out, _ := e.util(r, e.cmd.OnePasswordRunning()); out != "yes" {
		return "1Password isn't running on the remote Mac: open and unlock it by hand"
	}
	return ""
}

// MARK: 1Password

// after reports whether a request can be the answer to a trigger at since:
// it reached the rig after it, and the remote Mac issued it after it too
// (a request from before, sent again when a channel reconnects, is not).
// The two clocks may differ by 3 s; beyond that the rig answers nothing
// that it tells by time, which is the safe side.
func after(q *Request, since time.Time) bool {
	return !q.First.Before(since) && q.Ask.Issued >= since.Unix()-3
}

// opMatch accepts the request for the prompt the rig's own op raised: a
// 1Password request that came after the trigger and names that op.
func (e *Env) opMatch(since time.Time) func(*Request) bool {
	mine := "Probably requested by: " + e.cmd.OpArgv() + ","
	return func(q *Request) bool {
		return q.Ask.Kind == wire.KindOnePassword && after(q, since) && strings.Contains(q.Ask.Detail, mine)
	}
}

// strangers describes requests of a kind that came since a time and that
// the rig didn't take for its own.
func (e *Env) strangers(kind string, since time.Time) string {
	var found []string
	for _, q := range e.approver.Unclaimed() {
		if q.Ask.Kind == kind && !q.First.Before(since) {
			found = append(found, fmt.Sprintf("%q (%s)", q.Ask.Title, strings.ReplaceAll(q.Ask.Detail, "\n", " / ")))
		}
	}
	if len(found) == 0 {
		return ""
	}
	return "; a " + kind + " request came that the rig couldn't take for its own (issued after the trigger, and naming the rig's command), and didn't answer: " + strings.Join(found, ", ")
}

// opStart copies the op script to the remote Mac and starts it there over
// SSH, in the background (Commands.OpTrigger). The record's proc runs as
// long as op does.
func (e *Env) opStart(r *Result) *CommandRecord {
	path, _, ok := e.putScript(r, "op", ".sh", e.cmd.OpScript, opPidFile, opExitFile)
	if !ok {
		return &CommandRecord{Name: CmdOp, Trigger: true, Started: time.Now(), Exit: -1,
			Error: "the op script couldn't be copied to the remote Mac"}
	}
	// A leftover of an earlier op would read as this one's pid and end.
	e.util(r, e.cmd.RemoveFiles("", []string{e.workDir + "/" + opExitFile, e.workDir + "/" + opPidFile}))
	return e.trigger(r, e.cmd.OpTrigger(path, e.workDir))
}

// opStatus is op's exit status as its script wrote it to the exit file;
// ok is false when no status came (the script didn't start, or op
// outlasted the trigger's wait), and got then says what came.
func opStatus(trig *CommandRecord) (status int, got string, ok bool) {
	trig.settle()
	for _, l := range trig.Output {
		if v, found := strings.CutPrefix(l.Text, OpExitLine); found {
			if _, err := fmt.Sscan(v, &status); err == nil {
				return status, v, true
			}
			return -1, "an exit file that says " + strconv.Quote(v), false
		}
	}
	if said := firstLine(outputOf(trig)); said != "" {
		return -1, "no exit file (" + said + ")", false
	}
	return -1, "no exit file", false
}

// checkOpStatus checks op's exit status from its exit file.
func checkOpStatus(r *Result, trig *CommandRecord, want int) bool {
	status, got, ok := opStatus(trig)
	if ok {
		got = fmt.Sprint(status)
	}
	return r.check("op's exit status (its script's exit file)", ok && status == want, got, fmt.Sprint(want))
}

// stopOp ends the rig's op through its pid file, then waits for the
// trigger to report op's end. A trigger that still waits is interrupted:
// its trap ends op through the pid file too.
func (e *Env) stopOp(r *Result, trig *CommandRecord) {
	if trig.proc == nil || !trig.proc.Running() {
		trig.settle()
		return
	}
	e.util(r, e.cmd.StopOp(e.workDir))
	e.end(trig, e.cfg.Timing.Gone, false)
}

// opTrigger runs op and waits for its prompt's request; without one,
// missing says what came instead.
func (e *Env) opTrigger(r *Result) (trig *CommandRecord, q *RequestRecord, missing string) {
	trig = e.opStart(r)
	if trig.proc == nil {
		r.fail("op didn't start: %s", trig.Error)
		return trig, nil, ""
	}
	since := trig.proc.Started()
	q, missing = e.claimFrom(r, "primary", trig, e.cfg.Timing.ScreenDetect, e.opMatch(since))
	if q == nil {
		missing += e.strangers(wire.KindOnePassword, since)
	}
	return trig, q, missing
}

// opEnd waits for the rig's op to end. 1Password closes a prompt nobody
// answers after about a minute, and op ends with it: the rig touches
// nothing on the screen to get there. An op that outlasts that is the
// rig's own to stop, through the pid file its script wrote.
func (e *Env) opEnd(r *Result, trig *CommandRecord) {
	if trig.proc == nil {
		return
	}
	if trig.proc.Running() {
		started := time.Now()
		e.note(r, "waiting for 1Password to close its prompt (up to %v): op ends with it", e.cfg.Timing.Prompt)
		if trig.proc.Wait(e.ctx, e.cfg.Timing.Prompt) {
			e.note(r, "op ended %v later", time.Since(started).Round(100*time.Millisecond))
		} else {
			e.note(r, "op still runs: stopping it through its pid file (the rig's own process)")
			e.stopOp(r, trig)
		}
	}
	trig.settle()
	if status, got, ok := opStatus(trig); ok {
		e.note(r, "op's exit file says %d", status)
	} else {
		e.note(r, "op's exit status: %s", got)
	}
}

// rememberOnePassword notes, once per run, whether 1Password ran and how
// Keep 1Password Running was set, before a scenario changes either.
func (e *Env) rememberOnePassword(r *Result) {
	if e.onePassAtStart == "" {
		e.onePassAtStart, _ = e.util(r, e.cmd.OnePasswordRunning())
	}
	if e.keepOriginal == "" {
		out, _ := e.util(r, e.cmd.KeepRunningRead())
		switch out {
		case "1", "0":
			e.keepOriginal = out
		default:
			e.keepOriginal = "unset"
		}
	}
}

func opUnlocked(e *Env, r *Result) {
	t := e.cfg.Timing
	trig, q, missing := e.opTrigger(r)
	if trig.proc == nil {
		return
	}
	defer func() {
		e.opEnd(r, trig)
		e.screenCheck(r, "after "+r.Scenario)
	}()
	if q == nil {
		r.check("request received", false, missing, wire.KindOnePassword)
		return
	}
	if q.Secret != wire.SecretNone {
		r.skip = "1Password is locked (its prompt asks for the password): unlock it by hand first, the rig has no password"
		e.decide(r, q, Answer{}, t.Final)
		return
	}
	e.picture(r, q)
	st := e.decide(r, q, Answer{Approve: true}, t.Typing)
	if e.expect(r, st, "done", "authorized") {
		e.end(trig, t.Exit, false)
		checkOpStatus(r, trig, 0)
		return
	}
	// The remote side asks once more after a failure that wasn't an
	// answer: answer that too, as a person would, and say how it went.
	if st != nil {
		if again := e.claim(r, "retry", st.At, 5*time.Second, e.opMatch(st.At)); again != nil && again.Secret == wire.SecretNone {
			e.picture(r, again)
			if second := e.decide(r, again, Answer{Approve: true}, t.Typing); second != nil {
				e.note(r, "the second request ended %s (%s)", second.State, second.Note)
			}
		}
	}
}

func twoAtOnce(e *Env, r *Result) {
	t := e.cfg.Timing
	trig, q, missing := e.opTrigger(r)
	if trig.proc == nil {
		return
	}
	defer e.opEnd(r, trig)
	if q == nil {
		r.check("1Password request received", false, missing, wire.KindOnePassword)
		return
	}
	e.picture(r, q)
	marker := e.marker("twoatonce")
	question := confirmQuestion(marker)
	confirm := e.trigger(r, e.cmd.Confirm(question, 120))
	if confirm.proc == nil {
		r.fail("confirm didn't start: %s", confirm.Error)
		return
	}
	second, missing := e.claimFrom(r, "second", confirm, t.Detect, func(q *Request) bool { return q.Ask.Title == question })
	if second == nil {
		r.check("confirm request received while the prompt is open", false, missing, wire.KindConfirm)
		e.end(confirm, time.Second, true)
	} else {
		st := e.decide(r, second, Answer{Approve: true}, t.Final)
		r.check("confirm's final state", st != nil && st.State == "done", stateOf(st), "done")
		exit := e.end(confirm, t.Exit, false)
		r.check("confirm's exit status", exit == 0, fmt.Sprint(exit), "0")
	}
	q.refresh(e.approver)
	r.check("the 1Password request is still open", q.Final == nil, stateOf(q.Final), "pending")
	if q.Final != nil {
		return
	}
	if q.Secret == wire.SecretNone {
		st := e.decide(r, q, Answer{Approve: true}, t.Typing)
		e.expect(r, st, "done", "authorized")
		e.end(trig, t.Exit, false)
		checkOpStatus(r, trig, 0)
		return
	}
	// Locked: the one wrong password of the run is op-locked's.
	e.note(r, "1Password is locked: its request is denied here")
	e.expect(r, e.decide(r, q, Answer{}, t.Final), "denied", "")
}

func stateOf(s *Status) string {
	if s == nil {
		return "none"
	}
	return s.State
}

// quitOnePassword quits 1Password with the switch set as wanted.
func (e *Env) quitOnePassword(r *Result, keep string) bool {
	e.rememberOnePassword(r)
	if _, ok := e.util(r, e.cmd.KeepRunningWrite(keep)); !ok {
		r.skip = "the Keep 1Password Running switch couldn't be set on the remote Mac"
		return false
	}
	e.note(r, "Keep 1Password Running set to %s", keep)
	if out, _ := e.util(r, e.cmd.QuitOnePassword()); out != "quit" {
		r.skip = "1Password didn't quit within 10 s of the rig's request"
		return false
	}
	e.note(r, "1Password quit")
	return true
}

func opNotRunning(e *Env, r *Result) {
	t := e.cfg.Timing
	if !e.quitOnePassword(r, "0") {
		return
	}
	trig := e.opStart(r)
	if trig.proc == nil {
		r.fail("op didn't start: %s", trig.Error)
		return
	}
	since := trig.proc.Started()
	// Whichever comes first: op gives up, or a prompt's request arrives.
	q, _ := e.claimFrom(r, "primary", trig, t.ScreenDetect, e.opMatch(since))
	switch {
	case q != nil && q.Secret == wire.SecretOnePassword:
		r.Note = "op started 1Password, whose locked prompt was offered"
		e.picture(r, q)
		e.expect(r, e.decide(r, q, Answer{}, t.Final), "denied", "")
		e.opEnd(r, trig)
	case q != nil:
		r.check("1Password is locked after it started", false, "the prompt takes a click only", "a prompt with the password field")
		e.picture(r, q)
		e.decide(r, q, Answer{}, t.Final)
		e.opEnd(r, trig)
	case !trig.proc.Running():
		status, got, ok := opStatus(trig)
		if ok {
			got = fmt.Sprint(status)
			// From the trigger: the script's start is included.
			r.Note = fmt.Sprintf("op failed without a prompt %d ms after the trigger (exit %d)", trig.DurationMs, status)
		}
		r.check("op's exit status (its script's exit file)", ok && status != 0, got, "not 0")
	default:
		r.check("op ended or a prompt was offered", false, "neither within "+t.ScreenDetect.String()+e.strangers(wire.KindOnePassword, since), "one of them")
		e.stopOp(r, trig)
	}
	out, _ := e.util(r, e.cmd.OnePasswordRunning())
	e.note(r, "1Password running afterwards: %s", out)
	e.screenCheck(r, "after "+r.Scenario)
}

// waitOnePassword waits for 1Password to run again.
func (e *Env) waitOnePassword(r *Result, timeout time.Duration) (time.Duration, bool) {
	started := time.Now()
	for time.Since(started) < timeout && e.ctx.Err() == nil {
		if out, _ := e.util(r, e.cmd.OnePasswordRunning()); out == "yes" {
			return time.Since(started), true
		}
		select {
		case <-time.After(min(2*time.Second, timeout/10)):
		case <-e.ctx.Done():
		}
	}
	return time.Since(started), false
}

func (e *Env) settle() {
	select {
	case <-time.After(e.cfg.Timing.Settle):
	case <-e.ctx.Done():
	}
}

func opKeepRunning(e *Env, r *Result) {
	t := e.cfg.Timing
	if !e.quitOnePassword(r, "1") {
		return
	}
	took, ok := e.waitOnePassword(r, t.KeepRunning)
	if !r.check("the remote agent started 1Password again", ok, "not within "+t.KeepRunning.String(), "running") {
		return
	}
	e.note(r, "1Password runs again %v after it quit", took.Round(100*time.Millisecond))
	r.Note = fmt.Sprintf("the agent started 1Password again %v after it quit", took.Round(100*time.Millisecond))
	e.settle()
	trig, q, missing := e.opTrigger(r)
	if trig.proc == nil {
		return
	}
	defer func() {
		e.opEnd(r, trig)
		e.screenCheck(r, "after "+r.Scenario)
	}()
	if q == nil {
		r.check("request received", false, missing, wire.KindOnePassword)
		return
	}
	e.picture(r, q)
	r.check("the prompt asks for 1Password's password", q.Secret == wire.SecretOnePassword, q.Secret, wire.SecretOnePassword)
	// Denied: the one wrong password of the run is op-locked's.
	e.expect(r, e.decide(r, q, Answer{}, t.Final), "denied", "")
}

func opLocked(e *Env, r *Result) {
	t := e.cfg.Timing
	if e.wrongUsed[wire.KindOnePassword] {
		r.skip = "the wrong password was used for 1Password once in this run already: a second try may lock the account out"
		return
	}
	// A 1Password that just started is locked.
	e.rememberOnePassword(r)
	if out, _ := e.util(r, e.cmd.QuitOnePassword()); out != "quit" {
		r.skip = "1Password didn't quit within 10 s of the rig's request"
		return
	}
	if out, _ := e.util(r, e.cmd.StartOnePassword()); out != "yes" {
		r.skip = "1Password didn't start again on the remote Mac"
		return
	}
	e.note(r, "1Password quit and started again: it is locked")
	e.settle()
	trig, q, missing := e.opTrigger(r)
	if trig.proc == nil {
		return
	}
	defer func() {
		e.opEnd(r, trig)
		e.screenCheck(r, "after "+r.Scenario)
	}()
	if q == nil {
		r.check("request received", false, missing, wire.KindOnePassword)
		return
	}
	if q.Secret != wire.SecretOnePassword {
		r.skip = "1Password came up unlocked after a restart (its prompt takes a click only): the locked state can't be reached from here"
		e.decide(r, q, Answer{}, t.Final)
		return
	}
	e.picture(r, q)
	ans, _ := e.wrongPassword(wire.KindOnePassword)
	e.expect(r, e.decide(r, q, ans, t.Typing), "failed", "didn't take the password")
}

// MARK: Requesters

func fiveConfirms(e *Env, r *Result) {
	const n, open = 5, 3
	t := e.cfg.Timing
	e.pace(n)
	type one struct {
		question string
		cmd      *CommandRecord
		req      *RequestRecord
	}
	var all []*one
	for range n {
		o := &one{question: confirmQuestion(e.marker("five"))}
		o.cmd = e.start(r, e.cmd.Confirm(o.question, 120), true)
		all = append(all, o)
	}
	// Every confirm has either its request or its refusal before the rig
	// answers any: answering sooner would make room for the next.
	for _, o := range all {
		if o.cmd.proc == nil {
			r.fail("a confirm didn't start: %s", o.cmd.Error)
			continue
		}
		o.cmd.proc.WaitStarted(e.ctx, 15*time.Second)
		since := o.cmd.proc.Started()
		for deadline := time.Now().Add(t.Detect); time.Now().Before(deadline) && o.req == nil && o.cmd.proc.Running() && e.ctx.Err() == nil; {
			o.req = e.claim(r, "primary", since, 300*time.Millisecond, func(q *Request) bool { return q.Ask.Title == o.question })
		}
	}
	approved, refused := 0, 0
	for _, o := range all {
		if o.cmd.proc == nil {
			continue
		}
		if o.req == nil {
			exit := e.end(o.cmd, t.Exit, false)
			if exit == 2 && !o.cmd.Interrupted {
				refused++
			} else {
				r.fail("a confirm got no request and wasn't refused (exit %d)", exit)
			}
			continue
		}
		st := e.decide(r, o.req, Answer{Approve: true}, t.Final)
		exit := e.end(o.cmd, t.Exit, false)
		if st != nil && st.State == "done" && exit == 0 {
			approved++
		} else {
			r.fail("a confirm that was offered ended %s with exit %d", stateOf(st), exit)
		}
	}
	r.check("confirms offered and approved", approved >= open, fmt.Sprint(approved), fmt.Sprintf("at least %d", open))
	r.check("every confirm was approved or refused at once", approved+refused == n, fmt.Sprintf("%d of %d", approved+refused, n), fmt.Sprint(n))
	r.Note = fmt.Sprintf("%d approved, %d refused at once (the remote side allows a user %d open asks)", approved, refused, open)
}

func sudoGrant(e *Env, r *Result) {
	t := e.cfg.Timing
	first, second := e.marker("grant"), e.marker("granted")
	trig := e.trigger(r, e.cmd.SudoGrant(first, second))
	if trig.proc == nil {
		r.fail("the trigger didn't start: %s", trig.Error)
		return
	}
	q, missing := e.claimFrom(r, "primary", trig, t.Detect, func(q *Request) bool { return q.Ask.Title == SudoTitle(first) })
	if q == nil {
		r.check("request received", false, missing, wire.KindSudo)
		e.end(trig, time.Second, true)
		return
	}
	e.picture(r, q)
	if !r.check("the request can be granted", q.Grantable, fmt.Sprint(q.Grantable), "true") {
		e.note(r, "not grantable: denied, nothing more to test")
		e.decide(r, q, Answer{}, t.Final)
		e.end(trig, time.Second, true)
		return
	}
	e.expect(r, e.decide(r, q, Answer{Approve: true, Grant: true}, t.Final), "done", "")
	line, ok := trig.proc.WaitLine(e.ctx, t.Exit, GrantFirstExit)
	r.check("the first sudo's exit status", ok && line.Text == GrantFirstExit+"0", line.Text, GrantFirstExit+"0")
	begun, _ := trig.proc.WaitLine(e.ctx, t.Exit, GrantSecond)
	// The second sudo must end by itself, and no request for it may come.
	line, ok = trig.proc.WaitLine(e.ctx, t.Exit, GrantSecondExit)
	asked := e.claim(r, "second", begun.At, 300*time.Millisecond, func(q *Request) bool { return q.Ask.Title == SudoTitle(second) })
	r.check("the second sudo asked nobody", asked == nil, map[bool]string{true: "a request", false: "no request"}[asked != nil], "no request")
	if asked != nil {
		e.decide(r, asked, Answer{}, t.Final)
		e.end(trig, time.Second, true)
		return
	}
	r.check("the second sudo's exit status", ok && line.Text == GrantSecondExit+"0", line.Text, GrantSecondExit+"0")
	if ok {
		r.Note = fmt.Sprintf("the granted sudo took %d ms", line.At.Sub(begun.At).Milliseconds())
	}
	e.end(trig, t.Exit, !ok)
}

// MARK: Dialogs

// putScript copies a script into the rig's folder on the remote Mac: ext
// is ".command" for one that Terminal runs, ".sh" for the op script.
func (e *Env) putScript(r *Result, name, ext string, script func(dir, title string) []byte, leaves ...string) (path, title string, ok bool) {
	if e.workDir == "" {
		out, ok := e.util(r, e.cmd.WorkDir())
		if !ok || !strings.HasPrefix(out, "/") || strings.ContainsAny(out, "\n'") {
			return "", "", false
		}
		e.workDir = out
	}
	title = e.marker("window")
	path = fmt.Sprintf("%s/%s-%d%s", e.workDir, name, e.seq, ext)
	e.files = append(e.files, path)
	// The op script runs in several scenarios: its leaves are listed once.
	for _, leaf := range leaves {
		if !slices.Contains(e.files, e.workDir+"/"+leaf) {
			e.files = append(e.files, e.workDir+"/"+leaf)
		}
	}
	_, ok = e.util(r, e.cmd.PutFile(path, script(e.workDir, title)))
	return path, title, ok
}

func passwordDialog(e *Env, r *Result) {
	t := e.cfg.Timing
	if e.wrongUsed[wire.KindSecurityAgent] {
		r.skip = "the wrong password was used for a password dialog once in this run already"
		return
	}
	path, _, ok := e.putScript(r, "dialog", ".command", DialogScript, dialogPidFile, dialogExitFile)
	if !ok {
		r.skip = "the dialog script couldn't be copied to the remote Mac"
		return
	}
	// A leftover of an earlier dialog would read as this one's end.
	e.util(r, e.cmd.RemoveFiles("", []string{e.workDir + "/" + dialogExitFile, e.workDir + "/" + dialogPidFile}))
	e.pace(1)
	trig := e.start(r, e.cmd.OpenInTerminal(path), true)
	if trig.proc == nil {
		r.fail("Terminal couldn't be asked to run the script: %s", trig.Error)
		return
	}
	trig.proc.WaitStarted(e.ctx, 15*time.Second)
	since := trig.proc.Started()
	if exit := e.end(trig, t.Utility, false); exit != 0 {
		r.fail("open -a Terminal failed (exit %d): %s", exit, outputOf(trig))
		return
	}
	defer func() {
		// The dialog goes when the osascript that asked for it ends: the
		// rig's own process.
		e.util(r, e.cmd.KillPidFile(e.workDir+"/"+dialogPidFile))
		gone := false
		for deadline := time.Now().Add(t.Gone); time.Now().Before(deadline) && !gone && e.ctx.Err() == nil; {
			if _, ok := e.util(r, e.cmd.ReadFile(e.workDir+"/"+dialogExitFile)); ok {
				gone = true
			} else {
				time.Sleep(500 * time.Millisecond)
			}
		}
		r.check("the dialog's osascript ended after the rig stopped it", gone, map[bool]string{true: "ended", false: "still running"}[gone], "ended")
		e.screenCheck(r, "after "+r.Scenario)
	}()
	q := e.claim(r, "primary", since, t.ScreenDetect, func(q *Request) bool {
		return q.Ask.Kind == wire.KindSecurityAgent && after(q, since)
	})
	if q == nil {
		r.check("request received", false, "none within "+t.ScreenDetect.String(), wire.KindSecurityAgent)
		return
	}
	e.picture(r, q)
	ans, _ := e.wrongPassword(wire.KindSecurityAgent)
	e.expect(r, e.decide(r, q, ans, t.Typing), "failed", "was the password right?")
}

func lockScreen(e *Env, r *Result) {
	t := e.cfg.Timing
	if e.wrongUsed[wire.KindUnlock] {
		r.skip = "the wrong password was used at the lock screen once in this run already"
		return
	}
	roster, _, _ := e.approver.Roster()
	target := e.cfg.Target
	if target == "" && roster != nil && len(roster.Targets) == 1 {
		target = roster.Targets[0].ID
	}
	if target == "" || roster == nil || roster.Target(target) == nil {
		r.skip = "which computer to unlock isn't clear (the roster lists several, or none): pass --target ID"
		return
	}
	state, ok := e.util(r, e.cmd.ScreenLocked())
	if !ok {
		r.skip = "the remote Mac's lock state couldn't be read"
		return
	}
	if state != "locked" {
		path, _, ok := e.putScript(r, "lock", ".command", LockScript, lockExitFile)
		if ok {
			_, ok = e.util(r, e.cmd.OpenInTerminal(path))
		}
		for deadline := time.Now().Add(t.Gone); ok && time.Now().Before(deadline) && state != "locked" && e.ctx.Err() == nil; {
			time.Sleep(500 * time.Millisecond)
			state, _ = e.util(r, e.cmd.ScreenLocked())
		}
		if state != "locked" {
			r.skip = "the rig couldn't lock the remote Mac's screen: lock it by hand (Control-Command-Q) and run --scenarios " + lockScreenID
			return
		}
		e.note(r, "the rig locked the remote Mac's screen")
	}
	e.pace(1)
	since := time.Now()
	if err := e.approver.Unlock(target); err != nil {
		r.fail("sending the unlock request: %v", err)
		return
	}
	e.note(r, "unlock request sent for target %s", target)
	me := e.approver.ID()
	q := e.claim(r, "primary", since, t.Detect, func(q *Request) bool {
		return q.Ask.Kind == wire.KindUnlock && q.Ask.RequestedBy == me && after(q, since)
	})
	if q == nil {
		r.check("request received", false, "none within "+t.Detect.String(), wire.KindUnlock)
		return
	}
	e.picture(r, q)
	ans, _ := e.wrongPassword(wire.KindUnlock)
	e.expect(r, e.decide(r, q, ans, t.Typing), "failed", "was the password right?")
	r.Note = "the remote Mac is left locked"
	e.report.Warnings = append(e.report.Warnings, "The remote Mac's screen is locked now (the lock-screen scenario leaves it so): unlock it by hand.")
}
