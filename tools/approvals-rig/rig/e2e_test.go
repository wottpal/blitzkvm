package rig

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/wottpal/blitzkvm/approval/wire"
)

// scripted is a world whose remote Mac is the fake one.
type scripted struct {
	*world
	target   *fakeTarget
	mac      *fakeMac
	identity *Identity
	rig      *Approver
}

func newScripted(t *testing.T) *scripted {
	t.Helper()
	target := newFakeTarget(t)
	w := newWorld(t, false, target.target())
	// The target is connected before the rig joins: the new roster reaches
	// it over the link, as it reaches the real daemon.
	target.connect(w.ctx, w.srv.ApprovalsLinkAddr(), w.srv.Approvals().ID())
	id, err := w.enroll(w.base, "")
	if err != nil {
		t.Fatalf("enroll: %v", err)
	}
	return &scripted{world: w, target: target, mac: newFakeMac(t, target), identity: id, rig: w.approver(id)}
}

func (s *scripted) config(scenarios ...string) Config {
	return Config{Scenarios: scenarios, Timing: testTiming(), Logf: s.t.Logf,
		Commands: Commands{RemoteBin: DefaultRemoteBin, OpSubcommand: "vault list"}}
}

func (s *scripted) run(cfg Config) *Report {
	s.t.Helper()
	report, err := Run(s.ctx, cfg, s.rig, s.mac)
	if err != nil {
		s.t.Fatal(err)
	}
	return report
}

// outcomes lists "scenario: outcome" in the order they ran.
func outcomes(r *Report) []string {
	var out []string
	for _, res := range r.Results {
		out = append(out, res.Scenario+": "+res.Outcome)
	}
	return out
}

func wantOutcomes(t *testing.T, r *Report, want ...string) {
	t.Helper()
	got := outcomes(r)
	if strings.Join(got, "\n") != strings.Join(want, "\n") {
		for _, res := range r.Results {
			t.Logf("%s: %s: %s", res.Scenario, res.Outcome, res.Note)
		}
		t.Fatalf("outcomes:\n%s\nwant:\n%s", strings.Join(got, "\n"), strings.Join(want, "\n"))
	}
}

// writeReport writes the report where BLITZKVM_APPROVALS_RIG_OUT says (to
// look at it), else into a temporary folder.
func writeReport(t *testing.T, r *Report, name string) string {
	t.Helper()
	dir := t.TempDir()
	if out := os.Getenv("BLITZKVM_APPROVALS_RIG_OUT"); out != "" {
		dir = filepath.Join(out, name)
	}
	if err := r.Write(dir); err != nil {
		t.Fatal(err)
	}
	return dir
}

// checkReport checks what every report must hold, and that none of the
// rig's keys is in it.
func checkReport(t *testing.T, dir string, id *Identity) *Report {
	t.Helper()
	data, err := os.ReadFile(filepath.Join(dir, "report.json"))
	if err != nil {
		t.Fatal(err)
	}
	var parsed Report
	if err := json.Unmarshal(data, &parsed); err != nil {
		t.Fatalf("report.json: %v", err)
	}
	page, err := os.ReadFile(filepath.Join(dir, "index.html"))
	if err != nil {
		t.Fatal(err)
	}
	for _, part := range []string{`id="lightbox"`, "ArrowLeft", "ArrowRight", "data:image/jpeg;base64,", "approvals-rig leave", "<style>", "<script>"} {
		if !bytes.Contains(page, []byte(part)) {
			t.Errorf("index.html lacks %q", part)
		}
	}
	// One page that needs nothing else: no address in it is loaded.
	for _, part := range []string{`src="http`, `href="http`, "<link", "@import", "url("} {
		if bytes.Contains(page, []byte(part)) {
			t.Errorf("index.html reaches out: it has %q", part)
		}
	}
	entries, _ := os.ReadDir(dir)
	secrets := map[string][]byte{"presence": id.Presence, "transport": id.Transport, "seal": id.Seal}
	for _, entry := range entries {
		content, _ := os.ReadFile(filepath.Join(dir, entry.Name()))
		for name, key := range secrets {
			if bytes.Contains(content, []byte(wire.B64.EncodeToString(key))) || bytes.Contains(content, key) {
				t.Errorf("%s holds the rig's %s key", entry.Name(), name)
			}
		}
		if info, _ := entry.Info(); info != nil && info.Mode().Perm()&0o077 != 0 {
			t.Errorf("%s is readable by others (%04o)", entry.Name(), info.Mode().Perm())
		}
	}
	return &parsed
}

func result(t *testing.T, r *Report, scenario string) *Result {
	t.Helper()
	for _, res := range r.Results {
		if res.Scenario == scenario {
			return res
		}
	}
	t.Fatalf("no result for %s", scenario)
	return nil
}

// typed decodes the strokes the broker pressed on the emulated target.
func typed(inputs []string) string {
	var b strings.Builder
	for _, in := range inputs {
		code, ok := strings.CutPrefix(in, "stroke ")
		if !ok {
			continue
		}
		var usage, mods int
		fmt.Sscanf(code, "%02x:%02x", &usage, &mods)
		switch {
		case usage >= 0x04 && usage <= 0x1D:
			b.WriteByte(byte('a' + usage - 0x04))
		case usage == 0x2D:
			b.WriteByte('-')
		case usage == 0x28:
			b.WriteByte('\n')
		case usage == 0:
			b.WriteByte('^') // a modifier alone
		}
	}
	return b.String()
}

func TestRequesterScenarios(t *testing.T) {
	optIn(t)
	s := newScripted(t)
	cfg := s.config("confirm-approve", "confirm-deny", "confirm-expire", "five-confirms", "sudo-approve", "sudo-deny", "sudo-grant")
	cfg.CollectLogs = true
	report := s.run(cfg)
	wantOutcomes(t, report, "confirm-approve: passed", "confirm-deny: passed", "confirm-expire: passed", "five-confirms: passed",
		"sudo-approve: passed", "sudo-deny: passed", "sudo-grant: passed")

	dir := writeReport(t, report, "requesters")
	parsed := checkReport(t, dir, s.identity)
	approve := result(t, parsed, "confirm-approve")
	q := approve.Requests[0]
	if q.Timings.Detect == nil || q.Timings.Picture == nil || q.Timings.Act == nil || q.Timings.Total == nil {
		t.Errorf("confirm-approve lacks a time: %+v", q.Timings)
	}
	if q.Kind != wire.KindConfirm || q.Decision == nil || q.Decision.Decision != wire.Approve || q.Final == nil || q.Final.State != "done" {
		t.Errorf("confirm-approve's record: %+v", q)
	}
	if q.Picture == nil || q.Picture.File == "" || q.Picture.Width == 0 {
		t.Errorf("confirm-approve has no picture: %+v", q.Picture)
	} else if _, err := os.Stat(filepath.Join(dir, q.Picture.File)); err != nil {
		t.Error(err)
	}
	if got := approve.Commands[len(approve.Commands)-1]; got.Exit != 0 || !got.Trigger || got.DurationMs < 0 {
		t.Errorf("confirm-approve's trigger: %+v", got)
	}
	if deny := result(t, parsed, "sudo-deny"); !deny.Commands[0].Interrupted || deny.Requests[0].Final.State != "denied" {
		t.Errorf("sudo-deny: %+v", deny.Commands[0])
	}
	if five := result(t, parsed, "five-confirms"); !strings.HasPrefix(five.Note, "3 approved, 2 refused at once") {
		t.Errorf("five-confirms: %q", five.Note)
	}
	if grant := result(t, parsed, "sudo-grant"); len(grant.Requests) != 1 || grant.Requests[0].Decision.Grant != wire.MaxGrant {
		t.Errorf("sudo-grant asked %d times: %+v", len(grant.Requests), grant.Requests[0].Decision)
	}
	// The logs: the run's lines, and a line without a time with the one before it.
	log, err := os.ReadFile(filepath.Join(dir, "remote.log"))
	if err != nil || !strings.Contains(string(log), "asked sudo 0123\nits output, without a time\n") || strings.Contains(string(log), "an old line") {
		t.Errorf("remote.log: %v %q", err, log)
	}
	if agent, _ := os.ReadFile(filepath.Join(dir, "remote-agent.log")); !strings.Contains(string(agent), "started 1Password") {
		t.Errorf("remote-agent.log: %q", agent)
	}
	if parsed.LogCollection == nil || parsed.LogCollection.Outcome != Passed {
		t.Errorf("log collection: %+v", parsed.LogCollection)
	}
	// Nothing was pressed: these requests need no screen.
	if got := s.approvalInputs(); len(got) != 0 {
		t.Errorf("the broker pressed %v", got)
	}
	if len(parsed.Unexpected) != 0 {
		t.Errorf("unexpected requests: %+v", parsed.Unexpected)
	}
}

func TestScreenScenarios(t *testing.T) {
	optIn(t)
	s := newScripted(t)
	s.mac.promptLife = 1500 * time.Millisecond
	// The lock screen is named first and must still run last.
	report := s.run(s.config(lockScreenID, "op-unlocked", "two-at-once", "op-not-running", "op-keep-running", "op-locked", "password-dialog"))
	wantOutcomes(t, report, "op-unlocked: passed", "two-at-once: passed", "op-not-running: passed", "op-keep-running: passed",
		"op-locked: passed", "password-dialog: passed", "lock-screen: passed")

	dir := writeReport(t, report, "screen")
	parsed := checkReport(t, dir, s.identity)
	inputs := s.approvalInputs()
	// The Authorize button of the reported window, twice (op-unlocked, two-at-once).
	button := fmt.Sprintf("click %.4f,%.4f", (fakePrompt.X+fakePrompt.W-77)/fakeDisplay.W, (fakePrompt.Y+fakePrompt.H-61)/fakeDisplay.H)
	if n := strings.Count(strings.Join(inputs, "|"), button); n != 2 {
		t.Errorf("%d clicks on the button (%s) in %v", n, button, inputs)
	}
	// The wrong password and Return: once per kind (1Password, the dialog,
	// the lock screen after a Shift tap), and nothing else was typed.
	want := WrongPassword + "\n" + WrongPassword + "\n" + "^" + WrongPassword + "\n"
	if got := typed(inputs); got != want {
		t.Errorf("typed %q, want %q", got, want)
	}
	holds := strings.Count(strings.Join(inputs, "|"), "hold true")
	if holds == 0 || holds != strings.Count(strings.Join(inputs, "|"), "hold false") {
		t.Errorf("holds don't pair up: %v", inputs)
	}

	unlocked := result(t, parsed, "op-unlocked")
	if unlocked.Display == nil || *unlocked.Display != fakeDisplay {
		t.Errorf("op-unlocked's display: %+v", unlocked.Display)
	}
	p := unlocked.Requests[0].Picture
	if p == nil || p.Marked == "" || len(p.Marks) != 3 {
		t.Fatalf("op-unlocked's picture has no marks: %+v", p)
	}
	if _, err := os.Stat(filepath.Join(dir, p.Marked)); err != nil {
		t.Error(err)
	}
	if locked := result(t, parsed, "op-locked"); len(locked.Requests[0].Picture.Marks) != 5 ||
		locked.Requests[0].Decision.Secret != "wrong password" || !strings.Contains(locked.Note, "didn't take the password") {
		t.Errorf("op-locked: %q %+v", locked.Note, locked.Requests[0].Decision)
	}
	if screen := unlocked.Requests[len(unlocked.Requests)-1]; screen.Role != "screen-check" || screen.Picture == nil {
		t.Errorf("no picture of the screen after op-unlocked: %+v", screen)
	}
	if lock := result(t, parsed, lockScreenID); lock.Requests[0].RequestedBy != s.identity.ID() || !strings.Contains(lock.Note, "left locked") {
		t.Errorf("lock-screen: %q", lock.Note)
	}
	if !strings.Contains(strings.Join(parsed.Warnings, "\n"), "locked now") {
		t.Errorf("the report doesn't say the Mac is left locked: %v", parsed.Warnings)
	}

	// Put back: the switch, 1Password (running, so locked), the rig's files.
	s.mac.mu.Lock()
	keep, onePassword, files := s.mac.keep, s.mac.onePassword, len(s.mac.files)
	s.mac.mu.Unlock()
	if keep != "unset" || onePassword != "locked" || files != 0 {
		t.Errorf("left behind: keep %q, 1Password %q, %d files", keep, onePassword, files)
	}
	if !s.mac.screenLocked {
		t.Error("the lock-screen scenario should leave the Mac locked")
	}
}

func TestNegativeControls(t *testing.T) {
	optIn(t)
	clicks := func(s *scripted) int { return strings.Count(strings.Join(s.approvalInputs(), "|"), "click") }

	t.Run("a dialog that takes the wrong password fails", func(t *testing.T) {
		s := newScripted(t)
		s.mac.dialogTakesPassword = true
		report := s.run(s.config("password-dialog"))
		wantOutcomes(t, report, "password-dialog: failed")
		if !strings.Contains(report.Results[0].Note, `want "failed"`) {
			t.Errorf("note: %q", report.Results[0].Note)
		}
	})

	t.Run("a failure that isn't the wrong password's is a finding", func(t *testing.T) {
		s := newScripted(t)
		s.mac.dialogNote = "no key map from the agent; nothing was typed"
		report := s.run(s.config("password-dialog"))
		wantOutcomes(t, report, "password-dialog: failed")
		if !strings.Contains(report.Results[0].Note, "no key map from the agent") {
			t.Errorf("note: %q", report.Results[0].Note)
		}
	})

	t.Run("a locked 1Password is skipped, not passed, and gets no click", func(t *testing.T) {
		s := newScripted(t)
		s.mac.onePassword = "locked"
		report := s.run(s.config("op-unlocked"))
		wantOutcomes(t, report, "op-unlocked: skipped")
		if clicks(s) != 0 || typed(s.approvalInputs()) != "" {
			t.Errorf("the broker pressed %v", s.approvalInputs())
		}
		if d := report.Results[0].Requests[0].Decision; d == nil || d.Decision != wire.Deny {
			t.Errorf("the locked prompt's request wasn't denied: %+v", d)
		}
	})

	t.Run("another op's prompt is not answered", func(t *testing.T) {
		s := newScripted(t)
		s.mac.strangerOp = "/opt/homebrew/bin/op item get deploy-key"
		report := s.run(s.config("op-unlocked"))
		wantOutcomes(t, report, "op-unlocked: failed")
		if len(report.Unexpected) != 1 || report.Unexpected[0].Decision != nil || clicks(s) != 0 {
			t.Errorf("unexpected %+v, clicks %d", report.Unexpected, clicks(s))
		}
		if !strings.Contains(report.Results[0].Note, "couldn't take for its own") {
			t.Errorf("note: %q", report.Results[0].Note)
		}
	})

	t.Run("op's exit file decides op's exit status", func(t *testing.T) {
		s := newScripted(t)
		s.mac.opExit = "1"
		report := s.run(s.config("op-unlocked"))
		wantOutcomes(t, report, "op-unlocked: failed")
		// The prompt was authorized all the same: only the exit file fails it.
		if !strings.Contains(report.Results[0].Note, `op's exit status (its script's exit file): got "1", want "0"`) || clicks(s) != 1 {
			t.Errorf("note %q, clicks %d", report.Results[0].Note, clicks(s))
		}
	})

	t.Run("another op running skips the 1Password scenarios", func(t *testing.T) {
		s := newScripted(t)
		s.mac.otherOp = true
		report := s.run(s.config("op-unlocked", "op-locked"))
		wantOutcomes(t, report, "op-unlocked: skipped", "op-locked: skipped")
		if !strings.Contains(report.Results[0].Note, "(7001 /opt/homebrew/bin/op item get deploy-key)") {
			t.Errorf("note: %q", report.Results[0].Note)
		}
		if s.mac.ran(CmdOp) != 0 || s.mac.ran(CmdQuitOnePass) != 0 {
			t.Error("the rig touched 1Password all the same")
		}
	})

	t.Run("a sudo that can't be granted fails", func(t *testing.T) {
		s := newScripted(t)
		s.mac.notGrantable = true
		wantOutcomes(t, s.run(s.config("sudo-grant")), "sudo-grant: failed")
	})

	t.Run("the wrong password goes out once per kind", func(t *testing.T) {
		s := newScripted(t)
		cfg := s.config("op-locked")
		cfg.Repeat = 2
		report := s.run(cfg)
		wantOutcomes(t, report, "op-locked: passed", "op-locked: skipped")
		if got := typed(s.approvalInputs()); got != WrongPassword+"\n" {
			t.Errorf("typed %q", got)
		}
	})

	t.Run("a screen that doesn't lock skips the lock screen", func(t *testing.T) {
		s := newScripted(t)
		s.mac.lockFails = true
		report := s.run(s.config(lockScreenID))
		wantOutcomes(t, report, "lock-screen: skipped")
		if len(report.Results[0].Requests) != 0 || typed(s.approvalInputs()) != "" {
			t.Errorf("an unlock was asked for or typed: %v", s.approvalInputs())
		}
	})

	t.Run("a stranger's sudo is recorded and never answered", func(t *testing.T) {
		s := newScripted(t)
		stranger := s.target.raise(wire.Ask{Kind: wire.KindSudo, Title: "sudo shutdown -r now", Grantable: true}, 60)
		report := s.run(s.config("confirm-approve", "sudo-approve"))
		wantOutcomes(t, report, "confirm-approve: passed", "sudo-approve: passed")
		select {
		case d := <-stranger.decided:
			t.Fatalf("the rig answered someone else's sudo: %+v", d)
		default:
		}
		if len(report.Unexpected) != 1 || report.Unexpected[0].Title != "sudo shutdown -r now" || report.Unexpected[0].Decision != nil {
			t.Errorf("unexpected: %+v", report.Unexpected)
		}
		// And the approver refuses to, whoever asks it.
		if err := s.rig.Decide(report.Unexpected[0].req, Answer{Approve: true}); err == nil {
			t.Error("Decide took a request no scenario claimed")
		}
	})

	t.Run("an interrupted run puts things back", func(t *testing.T) {
		s := newScripted(t)
		s.mac.keep = "0"
		ctx, cancel := context.WithCancel(s.ctx)
		// While op-keep-running waits for 1Password's prompt to close.
		time.AfterFunc(900*time.Millisecond, cancel)
		report, err := Run(ctx, s.config("op-keep-running", "op-locked"), s.rig, s.mac)
		if err != nil {
			t.Fatal(err)
		}
		s.mac.mu.Lock()
		keep, onePassword := s.mac.keep, s.mac.onePassword
		s.mac.mu.Unlock()
		if !report.Aborted || keep != "0" || onePassword == "off" {
			t.Errorf("aborted %v, keep %q, 1Password %q; %v", report.Aborted, keep, onePassword, outcomes(report))
		}
		if report.ExitCode() == 0 {
			t.Error("an interrupted run exits 0")
		}
	})

	t.Run("the rig refuses an owner's seat", func(t *testing.T) {
		target := newFakeTarget(t)
		w := newWorld(t, false, target.target())
		w.owner.asOwner = true
		if _, err := w.enroll(w.base, ""); !errors.Is(err, ErrOwner) {
			t.Fatalf("enroll as an owner: %v", err)
		}
	})

	t.Run("a pairing code works once and only with its token", func(t *testing.T) {
		target := newFakeTarget(t)
		w := newWorld(t, false, target.target())
		code := w.owner.invite(w.base, "")
		inv, _ := ParseInvite(code)
		inv.Token = wire.Nonce(32) // someone who saw the JetKVM's keys, not the code
		if _, err := Enroll(w.ctx, EnrollOptions{Dir: t.TempDir(), Pairing: inv.String(), Timeout: time.Second}); err == nil {
			t.Fatal("enrolled with a made-up token")
		}
		if _, err := Enroll(w.ctx, EnrollOptions{Dir: w.dir, Pairing: code, Timeout: 5 * time.Second}); err != nil {
			t.Fatalf("the real code: %v", err)
		}
		if _, err := Enroll(w.ctx, EnrollOptions{Dir: t.TempDir(), Pairing: code, Timeout: time.Second}); err == nil {
			t.Fatal("the same code enrolled a second device")
		}
	})
}

// remoteBinary finds the built remote daemon (make -C remote).
func remoteBinary(t *testing.T) string {
	t.Helper()
	if bin := os.Getenv("BLITZKVM_REMOTE_BIN"); bin != "" {
		return bin
	}
	dir, _ := os.Getwd()
	for {
		if _, err := os.Stat(filepath.Join(dir, "go.mod")); err == nil {
			bin := filepath.Join(dir, "remote", "build", "blitzkvm-remote")
			if _, err := os.Stat(bin); err != nil {
				t.Skipf("no remote daemon at %s: build it with `make -C remote` (or set BLITZKVM_REMOTE_BIN)", bin)
			}
			return bin
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			t.Skip("not in the repository")
		}
		dir = parent
	}
}

// TestConfirmAgainstTheRealDaemon runs the confirm scenarios end to end:
// the real remote daemon (in user mode, on this Mac, with no agent and no
// window), the real broker in the emulator, a relay, and commands run
// locally in place of SSH.
func TestConfirmAgainstTheRealDaemon(t *testing.T) {
	optIn(t)
	bin := remoteBinary(t)
	// A short path: the daemon's socket lives in it.
	state, err := os.MkdirTemp("", "rig")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.RemoveAll(state) })
	daemon := func(args ...string) []byte {
		t.Helper()
		out, err := exec.Command(bin, append([]string{"daemon", "--user-mode", "--state", state}, args...)...).Output()
		if err != nil {
			t.Fatalf("blitzkvm-remote daemon %v: %v\n%s", args, err, out)
		}
		return out
	}
	var identity struct {
		ID  string     `json:"id"`
		Key wire.Bytes `json:"key"`
	}
	if err := json.Unmarshal(daemon("--print-identity"), &identity); err != nil {
		t.Fatal(err)
	}
	w := newWorld(t, true, wire.Target{ID: identity.ID, Name: "This Mac (user mode)", Key: identity.Key})
	genesis, _ := json.Marshal(w.owner.genesisEnv)
	if err := os.WriteFile(filepath.Join(state, "genesis.json"), genesis, 0o600); err != nil {
		t.Fatal(err)
	}
	daemon("--install-roster", filepath.Join(state, "genesis.json"))

	var log bytes.Buffer
	proc := exec.Command(bin, "daemon", "--user-mode", "--state", state, "--link", w.srv.ApprovalsLinkAddr())
	proc.Stdout, proc.Stderr = &log, &log
	if err := proc.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() {
		_ = proc.Process.Signal(syscall.SIGTERM)
		_ = proc.Wait()
		if t.Failed() {
			t.Logf("the remote daemon's log:\n%s", log.String())
		}
	})
	for deadline := time.Now().Add(10 * time.Second); w.srv.Approvals().State().Target == ""; time.Sleep(50 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatalf("the daemon didn't connect to the emulator's host link\n%s", log.String())
		}
	}

	// The rig joins through the relay alone (as an iPhone does), then runs
	// on both routes.
	id, err := w.enroll("", w.relay.url)
	if err != nil {
		t.Fatalf("enroll through the relay: %v", err)
	}
	id.Direct = w.base
	rig := w.approver(id)
	if !rig.wait(w.ctx, 5*time.Second, func() bool { return len(rig.conns) == 2 }) {
		t.Fatalf("routes up: %v (%s / %s)", rig.Up(), rig.LastError(RouteDirect), rig.LastError(RouteRelay))
	}

	timing := testTiming()
	timing.ConfirmExpiry = 10 // the daemon's shortest
	cfg := Config{Scenarios: []string{"confirm-approve", "confirm-deny", "confirm-expire", "five-confirms"}, Timing: timing, Logf: t.Logf,
		Commands: Commands{RemoteBin: bin, ConfirmExtra: "--user-mode --state " + shellQuote(state), OpSubcommand: "vault list"}}
	report, err := Run(w.ctx, cfg, rig, LocalRunner{})
	if err != nil {
		t.Fatal(err)
	}
	// The preflight looks for the installed remote side; here it is the binary.
	wantOutcomes(t, report, "confirm-approve: passed", "confirm-deny: passed", "confirm-expire: passed", "five-confirms: passed")
	dir := writeReport(t, report, "real-daemon")
	parsed := checkReport(t, dir, id)
	q := result(t, parsed, "confirm-approve").Requests[0]
	if q.Received[RouteDirect].IsZero() || q.Received[RouteRelay].IsZero() {
		t.Errorf("the request came on %v, want both routes", q.Received)
	}
	if q.Requester == nil || len(q.Requester.Chain) == 0 || q.Requester.Chain[0].Name != "blitzkvm-remote" {
		t.Errorf("requester: %+v", q.Requester)
	}
	if !strings.Contains(outputOf(result(t, parsed, "confirm-approve").Commands[0]), "BlitzKVM: approve on your iPhone or Mac (code "+q.Code+")") {
		t.Errorf("confirm's terminal doesn't show the request's code %s: %q", q.Code, outputOf(result(t, parsed, "confirm-approve").Commands[0]))
	}
	if expire := result(t, parsed, "confirm-expire"); expire.Requests[0].Decision != nil || *expire.Requests[0].Timings.Total < 9000 {
		t.Errorf("confirm-expire: %+v", expire.Requests[0])
	}
	if five := result(t, parsed, "five-confirms"); !strings.HasPrefix(five.Note, "3 approved, 2 refused at once") {
		t.Errorf("five-confirms: %q", five.Note)
	}
}
